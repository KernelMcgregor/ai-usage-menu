// Menu bar shots for directories that want the app "in the menu bar" (MacMenuBar.com): the top-right
// corner of a 2x Mac screen with our item and its panel open. The panel is the app's own render
// (shots/panel-*.png, from the app's tests), and the item is drawn with the app's own menu bar code
// (MenuGauge.drawBar and MenuItemVisual in app/Sources/MenuBarVisuals.swift). The wallpaper, the menu bar strip
// and the system items (battery, Wi-Fi, Control Center, clock) are recreated with SF Symbols.
//   swiftc -O menubar.swift -o /tmp/menubar && /tmp/menubar <kit folder>
import AppKit

let kit = URL(fileURLWithPath: CommandLine.arguments[1])
let scale: CGFloat = 2

/// One level bar as MenuGauge.drawBar draws it: a faint track and a solid fill as long as the usage.
func bar(_ percent: Double, in rect: NSRect, color: NSColor) {
    let r = rect.height / 2
    color.withAlphaComponent(0.3).setFill(); NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
    var fill = rect; fill.size.width = max(rect.height, rect.width * CGFloat(min(percent, 100)) / 100)
    color.setFill(); NSBezierPath(roundedRect: fill, xRadius: r, yRadius: r).fill()
}

/// The two-number item, as MenuItemVisual lays it out (1.1.1): a level bar beside each number,
/// session on top, then the numbers in 9 pt and 10 pt semibold monospaced digits.
func item(session: Double, weekly: Double) -> NSImage {
    let strings = [session, weekly].enumerated().map { index, value in
        NSAttributedString(string: "\(Int(value))%", attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: index == 0 ? 9 : 10, weight: .semibold), .foregroundColor: NSColor.white])
    }
    let width = ceil(strings.map { $0.size().width }.max() ?? 0)
    return NSImage(size: NSSize(width: 20 + width, height: 22), flipped: false) { _ in
        for (value, middle) in zip([session, weekly], [CGFloat(15.5), 6]) {
            bar(value, in: NSRect(x: 1, y: middle - 1.6, width: 14, height: 3.2), color: .white)
        }
        for (index, string) in strings.enumerated() {
            string.draw(at: NSPoint(x: 20 + (width - string.size().width) / 2, y: index == 0 ? 10 : -1))
        }
        return true
    }
}

func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSImage {
    let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight).applying(.init(paletteColors: [.white]))
    return NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
}

func render(panel: String, session: Double, weekly: Double, to name: String) throws {
    let panelImage = NSImage(contentsOf: kit.appendingPathComponent("shots/\(panel).png"))!
    let rep = panelImage.representations[0] as! NSBitmapImageRep
    let panelPt = CGSize(width: CGFloat(rep.pixelsWide) / scale, height: CGFloat(rep.pixelsHigh) / scale)
    let top = rep.colorAt(x: rep.pixelsWide / 2, y: 3) ?? .black
    let W: CGFloat = 920, barH: CGFloat = 24
    let H = barH + 12 + panelPt.height + 70
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(W * scale), pixelsHigh: Int(H * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = NSSize(width: W, height: H)
    NSGraphicsContext.saveGraphicsState()
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let cg = context.cgContext
    cg.translateBy(x: 0, y: H); cg.scaleBy(x: 1, y: -1) // top-left origin
    let flipped = NSGraphicsContext(cgContext: cg, flipped: true)
    NSGraphicsContext.current = flipped

    // Wallpaper: a calm abstract gradient, our own (no Apple wallpaper).
    NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.12, blue: 0.36, alpha: 1), NSColor(srgbRed: 0.07, green: 0.08, blue: 0.2, alpha: 1), NSColor(srgbRed: 0.24, green: 0.1, blue: 0.3, alpha: 1)])!
        .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -70)
    for (x, y, r, c) in [(W * 0.15, H * 0.75, H * 0.55, NSColor(srgbRed: 0.2, green: 0.3, blue: 0.75, alpha: 0.35)), (W * 0.9, H * 0.3, H * 0.5, NSColor(srgbRed: 0.55, green: 0.25, blue: 0.7, alpha: 0.3))] {
        NSGradient(colors: [c, c.withAlphaComponent(0)])!.draw(fromCenter: NSPoint(x: x, y: y), radius: 0, toCenter: NSPoint(x: x, y: y), radius: r, options: [])
    }

    // Menu bar strip.
    NSColor(white: 0.05, alpha: 0.42).setFill()
    NSRect(x: 0, y: 0, width: W, height: barH).fill()
    var x = W - 12
    let clock = NSAttributedString(string: "Fri Nov 27  9:41 AM", attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.white])
    x -= clock.size().width
    clock.draw(at: NSPoint(x: x, y: (barH - clock.size().height) / 2))
    for (name, size) in [("switch.2", 13.0), ("magnifyingglass", 13.5), ("wifi", 14.0), ("battery.100percent", 15.0)] {
        let image = symbol(name, size: size, weight: .medium)
        x -= 20 + image.size.width
        image.draw(in: NSRect(x: x, y: (barH - image.size.height) / 2, width: image.size.width, height: image.size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    let ours = item(session: session, weekly: weekly)
    x -= 18 + ours.size.width
    // The item is highlighted while its panel is open, as macOS draws it.
    NSColor(white: 1, alpha: 0.22).setFill()
    NSBezierPath(roundedRect: NSRect(x: x - 6, y: 2, width: ours.size.width + 12, height: barH - 4), xRadius: 5, yRadius: 5).fill()
    ours.draw(in: NSRect(x: x, y: 1, width: ours.size.width, height: ours.size.height), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    let itemCenter = x + ours.size.width / 2

    // The panel, as an open popover under the item: rounded, with its arrow and a soft shadow.
    let px = min(W - 10 - panelPt.width, itemCenter - panelPt.width / 2)
    let frame = NSRect(x: px, y: barH + 12, width: panelPt.width, height: panelPt.height)
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: itemCenter - 11, y: frame.minY + 1)); arrow.line(to: NSPoint(x: itemCenter, y: barH + 2)); arrow.line(to: NSPoint(x: itemCenter + 11, y: frame.minY + 1)); arrow.close()
    let shape = NSBezierPath(roundedRect: frame, xRadius: 12, yRadius: 12); shape.append(arrow)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: 14), blur: 40, color: NSColor.black.withAlphaComponent(0.55).cgColor)
    NSColor(srgbRed: 0.09, green: 0.1, blue: 0.16, alpha: 1).setFill(); shape.fill()
    cg.restoreGState()
    cg.saveGState()
    shape.addClip()
    panelImage.draw(in: frame, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    // Fill the arrow with the panel's header color so it reads as part of the popover.
    top.setFill(); arrow.fill()
    cg.restoreGState()
    NSColor(white: 1, alpha: 0.16).setStroke(); shape.lineWidth = 1; shape.stroke()
    // Hide the seam where the arrow meets the panel.
    top.setFill(); NSRect(x: itemCenter - 10.2, y: frame.minY - 0.6, width: 20.4, height: 2.2).fill()

    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: kit.appendingPathComponent("out/\(name).png"))
    print("ok", name, bitmap.pixelsWide, "x", bitmap.pixelsHigh)
}

try render(panel: "panel-dark", session: 30, weekly: 57, to: "menubar-scene-1")
try render(panel: "codex-full-dark", session: 30, weekly: 57, to: "menubar-scene-2")
try render(panel: "breakdown-tall-dark", session: 94, weekly: 57, to: "menubar-scene-3")
