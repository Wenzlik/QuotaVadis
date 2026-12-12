import AppKit
import QuotaCore

/// A vendor mark for one bar. `isTemplate` marks that `image` is a colourless alpha shape to be tinted;
/// `false` is a real, full-colour icon (e.g. an installed app's own `.icns`) drawn as-is.
struct MenuBarVendorMark {
    let image: NSImage
    let isTemplate: Bool
}

/// One drawn bar: its length (nil = no current reading, a dash), its status mark and its vendor mark.
struct MenuBarSlot {
    var percent: Double?
    var mark: MenuBarReading.Mark
    var icon: MenuBarVendorMark? = nil
    var isShortWindow = false
}

/// Renders the menu bar glyph ("Direction A"): 1–4 round 18 pt badges with a stable charcoal centre, the percent
/// as white digits inside (or beside), and usage carried by a neutral proportional arc on the rim — colour never
/// sits under the digits, so they keep the same contrast at every percentage. An optional monochrome vendor mark
/// sits ahead of each badge. Everything (every badge, mark, number, status mark) is one composed `NSImage`:
/// `MenuBarExtra`'s label only reliably renders a single Image plus a single Text (see the label-limitation
/// comment on `MenuBarLabel`), so a second sibling `Image` for a second bar was silently dropped — baking the
/// whole thing into one image sidesteps that. The image is non-template: the opaque centres provide their own
/// digit contrast on any wallpaper. The fill is neutral and carries only the length; the status is a mark after each
/// slot (§3.3): a diamond for watch, a triangle for likely, a stop sign for reached, a clock for a last reading.
/// `.classic` keeps the 0.5.6 look instead: 16 pt stroked capsule pills filled bottom-up, tiny outlined digits.
enum MenuBarBarImage {
    private static let discSize: CGFloat = 18
    private static let rimWidth: CGFloat = 2
    private static let classicHeight: CGFloat = 16
    private static let strokeWidth: CGFloat = 1.3
    private static let fillInset: CGFloat = 2.8
    private static let barGap: CGFloat = 5
    private static let besideTextGap: CGFloat = 3
    private static let iconGap: CGFloat = 3
    private static let charcoal = NSColor(red: 0x20 / 255, green: 0x24 / 255, blue: 0x2A / 255, alpha: 1)
    private static var besideFont: NSFont { .monospacedDigitSystemFont(ofSize: 11, weight: .semibold) }
    private static var insideFont: NSFont { .monospacedDigitSystemFont(ofSize: 9, weight: .semibold) }
    private static var classicInsideFont: NSFont { .monospacedDigitSystemFont(ofSize: 6.5, weight: .bold) }

    private static let markSize: CGFloat = 7
    private static let markGap: CGFloat = 2

    /// `placement` nil = numbers off; the marks stay. `showsIcons` false leaves the vendor marks out.
    static func render(slots: [MenuBarSlot], placement: MenuBarPercentPlacement?, style: MenuBarBadgeStyle = .circular,
                       showsIcons: Bool = true) -> NSImage {
        let circular = style == .circular
        // Circular gets a half-point margin around the 18 pt disc so the anti-aliased rim isn't clipped at the image edge.
        let height = circular ? discSize + 1 : classicHeight
        let iconSize: CGFloat = circular ? 12 : 11
        // Classic pills widen for inside text; circular badges are always a fixed disc.
        let slot = circular ? height : height * (placement == .inside ? 0.85 : 0.6)
        let bars = slots.isEmpty ? [MenuBarSlot(percent: nil, mark: .plain)] : slots
        let icons = bars.map { showsIcons ? $0.icon : nil }
        // Inside placement drops the "%" (just "72"); beside has room to spell it out. Missing data shows an en dash
        // (inside or beside, circular or classic) so an empty slot never reads as 0 (§3.3: no current reading, a dash).
        // With numbers off the dash stays, drawn inside: an empty track alone would look like 0%.
        let texts = bars.map { bar -> String? in
            guard let percent = bar.percent else { return "–" }
            guard let placement else { return nil }
            let whole = LimitPresentation.wholePercent(percent)
            return placement == .inside ? "\(whole)" : "\(whole)%"
        }
        let besideWidths = texts.map { placement == .beside ? ($0.map { ($0 as NSString).size(withAttributes: [.font: besideFont]).width } ?? 0) : 0 }
        let slotWidths = bars.indices.map { index in
            slot + (besideWidths[index] > 0 ? besideTextGap + besideWidths[index] : 0) + (icons[index] != nil ? iconSize + iconGap : 0)
                + (bars[index].mark != .plain ? markGap + markSize : 0)
        }
        let width = slotWidths.reduce(0, +) + CGFloat(max(0, bars.count - 1)) * barGap
        let image = NSImage(size: NSSize(width: max(width, slot), height: height), flipped: false) { _ in
            var x: CGFloat = 0
            for (index, bar) in bars.enumerated() {
                if let icon = icons[index] {
                    // Template marks are monochrome; a real app icon is drawn full-colour, as-is. Drawn smaller for a
                    // session/5h window so a same-provider pair (e.g. Claude 5h + Claude weekly) doesn't show two
                    // identical-looking marks.
                    drawIcon(icon.image, x: x, size: iconSize, height: height, tint: icon.isTemplate ? .labelColor : nil,
                             bold: circular, scale: bar.isShortWindow ? (circular ? 0.75 : 0.7) : 1)
                    x += iconSize + iconGap
                }
                let insideText = placement == .inside || (placement == nil && bar.percent == nil) ? texts[index] : nil
                if circular {
                    drawBadge(percent: bar.percent, x: x, insideText: insideText)
                } else {
                    drawPill(percent: bar.percent, x: x, width: slot, height: height, insideText: insideText)
                }
                x += slot
                if placement == .beside, let text = texts[index] {
                    let attrs: [NSAttributedString.Key: Any] = [.font: besideFont,
                                                                .foregroundColor: bar.percent == nil ? NSColor.secondaryLabelColor : NSColor.labelColor]
                    let size = (text as NSString).size(withAttributes: attrs)
                    (text as NSString).draw(at: NSPoint(x: x + besideTextGap, y: (height - size.height) / 2), withAttributes: attrs)
                    x += besideTextGap + size.width
                }
                if bar.mark != .plain {
                    drawMark(bar.mark, in: NSRect(x: x + markGap, y: (height - markSize) / 2, width: markSize, height: markSize))
                    x += markGap + markSize
                }
                x += barGap
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    /// The status shape after a slot. Shape, not colour alone, tells the states apart.
    private static func drawMark(_ mark: MenuBarReading.Mark, in rect: NSRect) {
        let path = NSBezierPath()
        switch mark {
        case .plain:
            return
        case .watch:
            path.move(to: NSPoint(x: rect.midX, y: rect.maxY))
            path.line(to: NSPoint(x: rect.maxX, y: rect.midY))
            path.line(to: NSPoint(x: rect.midX, y: rect.minY))
            path.line(to: NSPoint(x: rect.minX, y: rect.midY))
            path.close()
            watchColor.setFill()
            path.fill()
            outline(path)
        case .likely:
            path.move(to: NSPoint(x: rect.midX, y: rect.maxY))
            path.line(to: NSPoint(x: rect.maxX, y: rect.minY))
            path.line(to: NSPoint(x: rect.minX, y: rect.minY))
            path.close()
            likelyColor.setFill()
            path.fill()
            outline(path)
        case .reached:
            let inset = rect.width * 0.29
            let points: [(CGFloat, CGFloat)] = [(inset, 0), (rect.width - inset, 0), (rect.width, inset), (rect.width, rect.height - inset),
                          (rect.width - inset, rect.height), (inset, rect.height), (0, rect.height - inset), (0, inset)]
            for (i, p) in points.enumerated() {
                let point = NSPoint(x: rect.minX + p.0, y: rect.minY + p.1)
                if i == 0 { path.move(to: point) } else { path.line(to: point) }
            }
            path.close()
            reachedColor.setFill()
            path.fill()
            outline(path)
        case .lastRead:
            let face = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            face.lineWidth = 1
            NSColor.secondaryLabelColor.setStroke()
            face.stroke()
            path.move(to: NSPoint(x: rect.midX, y: rect.maxY - 1.5))
            path.line(to: NSPoint(x: rect.midX, y: rect.midY))
            path.line(to: NSPoint(x: rect.maxX - 1.5, y: rect.midY))
            path.lineWidth = 1
            path.stroke()
        }
    }

    /// Charcoal edge: the marks sit on the bare menu bar, and a yellow shape alone fades on a light wallpaper
    /// (~1.5:1). Against the edge every mark reads on light and dark bars alike.
    private static func outline(_ path: NSBezierPath) {
        path.lineWidth = 1
        path.lineJoinStyle = .round
        charcoal.setStroke()
        path.stroke()
    }

    private static let watchColor = NSColor(red: 0.98, green: 0.75, blue: 0.25, alpha: 1)
    private static let likelyColor = NSColor(red: 1.0, green: 0.55, blue: 0.2, alpha: 1)
    private static let reachedColor = NSColor(red: 0.96, green: 0.36, blue: 0.34, alpha: 1)
    /// Neutral length: never a usage colour (a red 31% read as trouble while on pace, §2.1).
    private static let circularFill = NSColor.white.withAlphaComponent(0.9)
    /// Classic's neutral fill: a mid grey in both appearances, so the white, dark-edged digits read over it and over
    /// the bare track (`labelColor` turned the fill white in dark mode, under white digits).
    private static let classicFill = NSColor.systemGray

    /// Draws `icon` at `scale` within its reserved slot (so badge/text spacing doesn't shift), centred. A
    /// template (alpha-mask) icon is tinted by painting `tint` over the shape it left behind — when `bold`, it is
    /// first drawn a second time a hair to each side for optical weight; `tint == nil` draws a real, full-colour
    /// icon as-is.
    private static func drawIcon(_ icon: NSImage, x: CGFloat, size slotSize: CGFloat, height: CGFloat, tint: NSColor?, bold: Bool, scale: CGFloat = 1) {
        let size = slotSize * scale
        let rect = NSRect(x: x + (slotSize - size) / 2, y: (height - size) / 2, width: size, height: size)
        guard let tint else {
            icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return
        }
        for dx: CGFloat in bold ? [-0.25, 0, 0.25] : [0] {
            icon.draw(in: rect.offsetBy(dx: dx, dy: 0), from: .zero, operation: .sourceOver, fraction: 1)
        }
        tint.setFill()
        // The bold copies spill a hair past `rect`, so widen the tint to cover them; classic tints just `rect` as in 0.5.6.
        (bold ? rect.insetBy(dx: -1, dy: 0) : rect).fill(using: .sourceAtop)
    }

    private static func drawBadge(percent: Double?, x: CGFloat, insideText: String?) {
        let disc = NSRect(x: x + 0.5, y: 0.5, width: discSize, height: discSize)
        charcoal.setFill()
        NSBezierPath(ovalIn: disc).fill()
        // Rim: faint full ring (keeps the badge outlined on dark bars), then the usage arc clockwise from 12 o'clock.
        let ring = disc.insetBy(dx: rimWidth / 2, dy: rimWidth / 2)
        let center = NSPoint(x: ring.midX, y: ring.midY)
        let ringPath = NSBezierPath(ovalIn: ring)
        ringPath.lineWidth = rimWidth
        NSColor.white.withAlphaComponent(0.22).setStroke()
        ringPath.stroke()
        if let percent, percent > 0 {
            // Floor at 4% of the circle so 1–3% still shows a visible tick instead of a sub-pixel sliver.
            let sweep = 360 * max(0.04, min(100, percent) / 100)
            let arc = NSBezierPath()
            arc.appendArc(withCenter: center, radius: ring.width / 2, startAngle: 90, endAngle: 90 - sweep, clockwise: true)
            arc.lineWidth = rimWidth
            arc.lineCapStyle = sweep < 360 ? .round : .butt
            circularFill.setStroke()
            arc.stroke()
        }
        guard let insideText else { return }
        // Shrink only when the text (i.e. "100") would overrun the charcoal centre.
        let room = discSize - rimWidth * 2 - 1
        var font = insideFont
        let natural = (insideText as NSString).size(withAttributes: [.font: font]).width
        if natural > room { font = .monospacedDigitSystemFont(ofSize: font.pointSize * room / natural, weight: .semibold) }
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let size = (insideText as NSString).size(withAttributes: attrs)
        (insideText as NSString).draw(at: NSPoint(x: disc.midX - size.width / 2, y: disc.midY - size.height / 2), withAttributes: attrs)
    }

    /// The 0.5.6 pill: a stroked capsule track filled bottom-up in a neutral colour, digits outlined in black.
    private static func drawPill(percent: Double?, x: CGFloat, width: CGFloat, height: CGFloat, insideText: String?) {
        let track = NSRect(x: x + strokeWidth / 2, y: strokeWidth / 2, width: width - strokeWidth, height: height - strokeWidth)
        let trackPath = NSBezierPath(roundedRect: track, xRadius: track.width / 2, yRadius: track.width / 2)
        trackPath.lineWidth = strokeWidth
        NSColor.labelColor.withAlphaComponent(0.7).setStroke()
        trackPath.stroke()
        if let percent, percent > 0 {
            let fillRect = NSRect(x: x + fillInset, y: fillInset, width: width - fillInset * 2, height: height - fillInset * 2)
            let fillHeight = fillRect.height * min(100, max(0, percent)) / 100
            if fillRect.width > 0, fillHeight > 0 {
                let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: fillRect.width / 2, yRadius: fillRect.width / 2)
                NSGraphicsContext.saveGraphicsState()
                fillPath.addClip()
                NSBezierPath(rect: NSRect(x: fillRect.minX, y: fillRect.minY, width: fillRect.width, height: fillHeight)).addClip()
                classicFill.setFill()
                NSBezierPath(rect: fillRect).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        guard let insideText else { return }
        // White with a dark stroke so the number stays legible over both the grey fill and the bare track.
        let attrs: [NSAttributedString.Key: Any] = [
            .font: classicInsideFont, .foregroundColor: NSColor.white,
            .strokeColor: NSColor.black.withAlphaComponent(0.65), .strokeWidth: -3.0,
        ]
        let size = (insideText as NSString).size(withAttributes: attrs)
        (insideText as NSString).draw(at: NSPoint(x: x + (width - size.width) / 2, y: (height - size.height) / 2), withAttributes: attrs)
    }
}
