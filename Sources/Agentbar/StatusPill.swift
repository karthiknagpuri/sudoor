import AppKit

/// The status item as a Cityflo-style capsule: a dark rounded pill holding the
/// dino mark and "Agentbar" wordmark on the left and live values in brand green
/// on the right. The whole thing is one non-template image, so it keeps its
/// colors on both light and dark menu bars and over any wallpaper.
///
/// Rendering uses a drawing-handler image, so AppKit rasterizes it at the
/// display's backing scale — crisp on Retina without managing reps by hand.
enum StatusPill {
    /// What the pill shows. `bob` is the dino's vertical offset for the
    /// attention animation (0 when idle).
    struct Content: Equatable {
        /// nil = no request waiting; true/false = blink phase (filled / ring).
        var pendingDot: Bool?
        var count: String?
        var speed: String?
        var bob: CGFloat = 0
    }

    static let green = NSColor(srgbRed: 0.29, green: 0.87, blue: 0.53, alpha: 1)   // #4ADE87
    static let background = NSColor(srgbRed: 0.09, green: 0.09, blue: 0.10, alpha: 0.96)
    static let hairline = NSColor(white: 1, alpha: 0.12)
    static let ink = NSColor(white: 0.97, alpha: 1)

    static let canvasHeight: CGFloat = 22
    static let pillHeight: CGFloat = 20
    static let markSize: CGFloat = 15

    private static let padLeft: CGFloat = 7
    private static let padRight: CGFloat = 9
    private static let markGap: CGFloat = 4
    private static let sectionGap: CGFloat = 8
    private static let valueGap: CGFloat = 6
    private static let dotDiameter: CGFloat = 6

    /// SF Rounded, matching the soft geometry of the capsule. Digits stay
    /// monospaced so the counter and speed don't jitter as values change.
    static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        if let d = base.fontDescriptor.withDesign(.rounded), let f = NSFont(descriptor: d, size: size) {
            return f
        }
        return base
    }

    private static var cachedMark: (source: ObjectIdentifier, image: NSImage)?

    /// The dino mark tinted solid white (the bundled asset is a template).
    /// Cached per source image; the pill re-renders often while animating.
    static func whiteMark(from template: NSImage) -> NSImage {
        if let c = cachedMark, c.source == ObjectIdentifier(template) { return c.image }
        let ratio = template.size.height > 0 ? template.size.width / template.size.height : 1
        let size = NSSize(width: (markSize * ratio).rounded(), height: markSize)
        let img = NSImage(size: size, flipped: false) { rect in
            template.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            ink.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        img.isTemplate = false
        cachedMark = (ObjectIdentifier(template), img)
        return img
    }

    static func render(_ content: Content, mark template: NSImage) -> NSImage {
        let mark = whiteMark(from: template)
        let wordmark = NSAttributedString(
            string: "Agentbar",
            attributes: [.font: font(11.5, .bold), .foregroundColor: ink, .kern: -0.2])

        var values: [NSAttributedString] = []
        if let count = content.count {
            values.append(NSAttributedString(
                string: count,
                attributes: [.font: font(12, .bold), .foregroundColor: green]))
        }
        if let speed = content.speed {
            values.append(NSAttributedString(
                string: speed,
                attributes: [.font: font(11, .semibold), .foregroundColor: green]))
        }

        // Layout, left to right.
        var x = padLeft
        let markX = x; x += mark.size.width + markGap
        let wordX = x; x += ceil(wordmark.size().width)
        var dotX: CGFloat?
        if content.pendingDot != nil {
            x += sectionGap
            dotX = x; x += dotDiameter
        }
        var valueXs: [CGFloat] = []
        for (i, v) in values.enumerated() {
            x += (i == 0 && dotX == nil) ? sectionGap : valueGap
            valueXs.append(x); x += ceil(v.size().width)
        }
        x += padRight
        let width = ceil(x)

        let img = NSImage(size: NSSize(width: width, height: canvasHeight), flipped: false) { rect in
            let pill = NSRect(x: 0.5, y: (canvasHeight - pillHeight) / 2 + 0.5,
                              width: rect.width - 1, height: pillHeight - 1)
            let path = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
            background.setFill(); path.fill()
            hairline.setStroke(); path.lineWidth = 1; path.stroke()

            let midY = rect.midY
            mark.draw(in: NSRect(x: markX, y: midY - mark.size.height / 2 + content.bob,
                                 width: mark.size.width, height: mark.size.height),
                      from: .zero, operation: .sourceOver, fraction: 1)
            drawCentered(wordmark, x: wordX, midY: midY)

            if let dotX, let filled = content.pendingDot {
                let dot = NSRect(x: dotX, y: midY - dotDiameter / 2, width: dotDiameter, height: dotDiameter)
                let circle = NSBezierPath(ovalIn: filled ? dot : dot.insetBy(dx: 0.75, dy: 0.75))
                green.set()
                if filled { circle.fill() } else { circle.lineWidth = 1.5; circle.stroke() }
            }
            for (v, vx) in zip(values, valueXs) { drawCentered(v, x: vx, midY: midY) }
            return true
        }
        img.isTemplate = false
        return img
    }

    /// Vertically centres text on the cap height rather than the line box, so
    /// wordmark and values sit on a shared optical centre inside the pill.
    private static func drawCentered(_ s: NSAttributedString, x: CGFloat, midY: CGFloat) {
        guard let f = s.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else {
            s.draw(at: NSPoint(x: x, y: midY - s.size().height / 2)); return
        }
        let baseline = midY - f.capHeight / 2
        s.draw(at: NSPoint(x: x, y: baseline + f.descender))
    }
}
