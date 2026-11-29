import AppKit
import SwiftUI

/// The office's colours: a warm daytime office in light mode, the same office in the evening (lamps
/// and screens doing the lighting) in dark mode. Every object is lit from the upper left, so each box
/// shows a light top, a mid front (+y) face and a darker side (+x) face.
struct OfficePalette {
    struct Faces {
        let top: Color, front: Color, side: Color

        init(_ hex: UInt32, dark: Bool = false) {
            let base = Palette.hex(hex)
            top = Color(nsColor: base)
            front = Color(nsColor: Self.shade(base, dark ? 0.78 : 0.86))
            side = Color(nsColor: Self.shade(base, dark ? 0.62 : 0.72))
        }

        init(_ color: NSColor) {
            top = Color(nsColor: color)
            front = Color(nsColor: Self.shade(color, 0.86))
            side = Color(nsColor: Self.shade(color, 0.72))
        }

        static func shade(_ c: NSColor, _ f: CGFloat) -> NSColor {
            let c = c.usingColorSpace(.sRGB) ?? c
            return NSColor(srgbRed: c.redComponent * f, green: c.greenComponent * f, blue: c.blueComponent * f, alpha: c.alphaComponent)
        }
    }

    let dark: Bool
    let backdrop: Color
    let wood: Color, plank: Color
    let corridor: Color
    let concrete: Color
    let carpets: [Color]
    let spareCarpet: Color
    let lounge: Color
    let wall: Faces
    let desk: Faces
    let table: Faces
    let chair: Faces
    let monitor: Faces
    let rack: Faces
    let counter: Faces
    let pot: Faces
    let leaf: Color, leafDark: Color
    let glass: Color
    let window: Color
    let screenOff: Color
    let ink: Color
    let label: Color
    let labelText: Color
    let shadow: Color

    static func of(_ scheme: ColorScheme) -> OfficePalette {
        scheme == .dark ? night : day
    }

    static let day = OfficePalette(
        dark: false, backdrop: Color(nsColor: Palette.hex(0xEFE9E1)),
        wood: Color(nsColor: Palette.hex(0xE9D6BB)), plank: Color(nsColor: Palette.hex(0xDCC5A6)),
        corridor: Color(nsColor: Palette.hex(0xE2DBD0)), concrete: Color(nsColor: Palette.hex(0xD5D3CF)),
        carpets: [0xCBDCCB, 0xD8D2E8, 0xCCDFEA, 0xEBD6CC].map { Color(nsColor: Palette.hex($0)) },
        spareCarpet: Color(nsColor: Palette.hex(0xE6E1D8)), lounge: Color(nsColor: Palette.hex(0xE4D9C9)),
        wall: Faces(0xF8F5F0), desk: Faces(0xC99D6E), table: Faces(0xB98A5C), chair: Faces(0x4B5466),
        monitor: Faces(0x3A3F4B), rack: Faces(0x3C4250), counter: Faces(0xF1ECE4), pot: Faces(0xC8704E),
        leaf: Color(nsColor: Palette.hex(0x6E9E63)), leafDark: Color(nsColor: Palette.hex(0x55854D)),
        glass: Color(nsColor: Palette.hex(0xA9CBDD, alpha: 0.22)), window: Color(nsColor: Palette.hex(0xBFDDF0)),
        screenOff: Color(nsColor: Palette.hex(0x59606F)), ink: Color(nsColor: Palette.hex(0x2B2723)),
        label: Color.white.opacity(0.92), labelText: Color(nsColor: Palette.hex(0x2B2723)),
        shadow: Color.black.opacity(0.13))

    static let night = OfficePalette(
        dark: true, backdrop: Color(nsColor: Palette.hex(0x15171F)),
        wood: Color(nsColor: Palette.hex(0x3A3129)), plank: Color(nsColor: Palette.hex(0x332B24)),
        corridor: Color(nsColor: Palette.hex(0x2D2A27)), concrete: Color(nsColor: Palette.hex(0x2B2D31)),
        carpets: [0x2D3A32, 0x34304A, 0x2B3A45, 0x41332E].map { Color(nsColor: Palette.hex($0)) },
        spareCarpet: Color(nsColor: Palette.hex(0x2F2D2B)), lounge: Color(nsColor: Palette.hex(0x352E28)),
        wall: Faces(0x4A4640, dark: true), desk: Faces(0x7A5B3F, dark: true), table: Faces(0x6B4E35, dark: true),
        chair: Faces(0x2C313C, dark: true), monitor: Faces(0x23262E, dark: true), rack: Faces(0x262A33, dark: true),
        counter: Faces(0x56514A, dark: true), pot: Faces(0x8A4B34, dark: true),
        leaf: Color(nsColor: Palette.hex(0x4C7346)), leafDark: Color(nsColor: Palette.hex(0x3A5E36)),
        glass: Color(nsColor: Palette.hex(0x8FB4C8, alpha: 0.14)), window: Color(nsColor: Palette.hex(0x2A3B5C)),
        screenOff: Color(nsColor: Palette.hex(0x2E3340)), ink: Color(nsColor: Palette.hex(0x111215)),
        label: Color(nsColor: Palette.hex(0x262A36, alpha: 0.94)), labelText: Color(nsColor: Palette.hex(0xECE8E1)),
        shadow: Color.black.opacity(0.35))

    /// Skin tones and hair colours, picked per session.
    static let skins: [UInt32] = [0xF2CBA8, 0xE2B08A, 0xC68E64, 0x9C6B45, 0x6F4A2F]
    static let hairs: [UInt32] = [0x2B211C, 0x4A3226, 0x7B4A2A, 0xC9A061, 0x8C8C8C, 0x1E2230, 0xA2452F]

    /// A shirt in the project's colour.
    func shirt(_ hue: Double) -> Faces {
        Faces(NSColor(hue: hue, saturation: dark ? 0.42 : 0.48, brightness: dark ? 0.62 : 0.80, alpha: 1))
    }
}

/// Where things land on screen: the floor scaled to fit, and centred.
struct OfficeFrame {
    let tile: Double
    let offset: CGPoint

    init(plan: OfficePlan, in size: CGSize, top: Double, zoom: Double = 1) {
        // Bounds are linear in the tile size, so measure at 1 and scale; leave headroom for the back
        // walls and the bubbles over the back row.
        let unit = plan.bounds(tile: 1).insetBy(dx: -0.3, dy: -0.25).offsetBy(dx: 0, dy: -0.35)
        let fit = min((size.width - 32) / unit.width, (size.height - top - 24) / unit.height)
        tile = min(max(fit, 22), 104) * zoom
        offset = CGPoint(x: (size.width - unit.width * tile) / 2 - unit.minX * tile,
                         y: top + max(0, (size.height - top - unit.height * tile) / 2) - unit.minY * tile)
    }

    func pt(_ x: Double, _ y: Double, _ z: Double = 0) -> CGPoint {
        let p = Office.project(CGPoint(x: x, y: y), z: z, tile: tile)
        return CGPoint(x: p.x + offset.x, y: p.y + offset.y)
    }

    func pt(_ p: CGPoint, _ z: Double = 0) -> CGPoint { pt(p.x, p.y, z) }

    /// A screen point back to the floor's own coordinates (for hit testing).
    func local(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x - offset.x, y: p.y - offset.y) }
}

/// Drawing helpers over one GraphicsContext.
struct OfficePen {
    var ctx: GraphicsContext
    let f: OfficeFrame
    var u: Double { f.tile }

    func poly(_ pts: [CGPoint], _ color: Color) {
        var p = Path()
        p.addLines(pts)
        p.closeSubpath()
        ctx.fill(p, with: .color(color))
    }

    /// A box on the floor (or lifted to `z`), drawn as its three faces you can see.
    func box(_ x: Double, _ y: Double, _ w: Double, _ d: Double, z: Double = 0, h: Double, _ c: OfficePalette.Faces,
             top: Bool = true) {
        let z1 = z + h
        poly([f.pt(x, y + d, z), f.pt(x + w, y + d, z), f.pt(x + w, y + d, z1), f.pt(x, y + d, z1)], c.front)
        poly([f.pt(x + w, y, z), f.pt(x + w, y + d, z), f.pt(x + w, y + d, z1), f.pt(x + w, y, z1)], c.side)
        if top { poly([f.pt(x, y, z1), f.pt(x + w, y, z1), f.pt(x + w, y + d, z1), f.pt(x, y + d, z1)], c.top) }
    }

    /// A flat patch of floor.
    func floor(_ x: Double, _ y: Double, _ w: Double, _ d: Double, _ color: Color, z: Double = 0) {
        poly([f.pt(x, y, z), f.pt(x + w, y, z), f.pt(x + w, y + d, z), f.pt(x, y + d, z)], color)
    }

    func floorOutline(_ x: Double, _ y: Double, _ w: Double, _ d: Double, _ color: Color, width: Double = 2, dash: [CGFloat] = []) {
        var p = Path()
        p.addLines([f.pt(x, y), f.pt(x + w, y), f.pt(x + w, y + d), f.pt(x, y + d)])
        p.closeSubpath()
        ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineJoin: .round, dash: dash))
    }

    /// A soft shadow on the floor.
    func shadow(_ at: CGPoint, _ rx: Double, _ color: Color) {
        let c = f.pt(at)
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - rx * u, y: c.y - rx * u * 0.42, width: rx * u * 2, height: rx * u * 0.84)), with: .color(color))
    }

    /// The size a pill around `text` takes.
    func measure(_ text: Text, padding: Double = 5) -> CGSize {
        let size = ctx.resolve(text).measure(in: CGSize(width: 400, height: 100))
        return CGSize(width: size.width + padding * 2, height: size.height + padding * 0.8)
    }

    /// A pill with text in it, filling `rect`.
    func pill(_ text: Text, in rect: CGRect, fill: Color, stroke: Color? = nil, dash: [CGFloat] = []) {
        // A capsule for one line; rounded corners for two.
        let shape = Path(roundedRect: rect, cornerRadius: min(rect.height / 2, 11))
        var shadowed = ctx
        shadowed.addFilter(.shadow(color: .black.opacity(0.12), radius: 2, y: 1))
        shadowed.fill(shape, with: .color(fill))
        if let stroke { ctx.stroke(shape, with: .color(stroke), style: StrokeStyle(lineWidth: 1, dash: dash)) }
        ctx.draw(ctx.resolve(text), at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
    }

    /// A pill with text in it, centred at `at` (or with its bottom there).
    @discardableResult
    func pill(_ text: Text, at: CGPoint, fill: Color, stroke: Color? = nil, dash: [CGFloat] = [], above: Bool = false,
              padding: Double = 5) -> CGRect {
        let r = ctx.resolve(text)
        let s = r.measure(in: CGSize(width: 400, height: 100))
        let h = s.height + padding * 0.8, w = s.width + padding * 2
        let rect = CGRect(x: at.x - w / 2, y: above ? at.y - h : at.y - h / 2, width: w, height: h)
        let shape = Path(roundedRect: rect, cornerRadius: h / 2)
        var shadowed = ctx
        shadowed.addFilter(.shadow(color: .black.opacity(0.12), radius: 2, y: 1))
        shadowed.fill(shape, with: .color(fill))
        if let stroke { ctx.stroke(shape, with: .color(stroke), style: StrokeStyle(lineWidth: 1, dash: dash)) }
        ctx.draw(r, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
        return rect
    }
}
