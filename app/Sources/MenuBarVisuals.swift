import AppKit

// Drawing for the menu bar item: the level bars, the provider glyph and the
// one- or two-number label. Pure functions of the current reading and options.

@MainActor
enum MenuGauge {
    /// One level bar: a faint full-width track and a solid fill as long as the usage, the same
    /// track-and-fill look as the Dock rings (Nav picked bars over three rising bars, 2026-11-29).
    static func drawBar(percent: Double, in rect: NSRect, color: NSColor) {
        let radius = rect.height / 2
        color.withAlphaComponent(0.3).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        var fill = rect
        fill.size.width = max(rect.height, rect.width * CGFloat(min(max(percent, 0), 100)) / 100)
        color.setFill()
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }

    /// The single-number icon: one level bar. It is a template image, so macOS draws it black or
    /// white to match the menu bar, in light, dark and tinted wallpapers alike.
    static func image(percent: Double, thresholds: Thresholds, appearance: NSAppearance? = nil) -> NSImage {
        let tier = thresholds.tier(percent)
        let image = NSImage(size: .init(width: 18, height: 18), flipped: false) { _ in
            drawBar(percent: percent, in: NSRect(x: 2, y: 7, width: 14, height: 4), color: .black)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = ["low", "medium", "high"][tier - 1] + " usage"
        return image
    }
}

extension UsageStore {
    func menuValue(_ key: String, options: DisplayOptions) -> Indicator {
        let choice = key == "auto" ? options.menuProvider : key
        // Keep the provider the user chose, even while it has no reading (it then shows its warning).
        // Fall back to Auto only when that provider is turned off or not installed.
        let chosenUsable = enabled.contains { $0.id == choice } && snapshots[choice]?.state != .notInstalled
        let id = chosenUsable ? choice : "auto"
        let pool: [any Provider] = chosenUsable ? enabled.filter { $0.id == choice } : displayProviders
        if options.twoMenuNumbers && options.showPercent {
            let pair = menuPair(key, options: options)
            if case let .value(_, glyph) = pair.indicator, let peak = [pair.session, pair.weekly].compactMap({ $0 }).max() { return .value(peak, glyph) }
            return pair.indicator
        }
        return Indicator.select(providers: pool, snapshots: snapshots, providerID: id, window: options.menuWindow, weeklyModel: options.menuWeeklyModel, at: .now)
    }

    /// Time left until the shown window resets, when the single number is a full window, so the
    /// menu bar reads "2h" instead of "100%" while you wait (Nav, 2026-11-26).
    func menuCountdown(_ value: Indicator, options: DisplayOptions) -> TimeInterval? {
        guard case let .value(percent, glyph) = value, percent >= 100, let provider = enabled.first(where: { $0.glyph == glyph }) else { return nil }
        let window = options.menuWindow == .weekly ? WindowChoice.weekly : .session
        return DockSnapshot.timeLeft(snapshots[provider.id], window, weeklyModel: window == .weekly ? options.menuWeeklyModel : "", at: .now)
            ?? DockSnapshot.timeLeft(snapshots[provider.id], window == .weekly ? .session : .weekly, weeklyModel: options.menuWeeklyModel, at: .now)
    }

    func menuPair(_ key: String, options: DisplayOptions) -> DockSnapshot {
        var selection = options
        selection.dockProvider = key == "auto" ? options.menuProvider : key
        selection.dockWindow = .session
        selection.dockWeeklyModel = options.menuWeeklyModel
        var pair = DockSnapshot.resolve(providers: displayProviders, snapshots: snapshots, options: selection, now: .now)
        if pair.session == nil, pair.weekly != nil {
            selection.dockWindow = .weekly
            pair = DockSnapshot.resolve(providers: displayProviders, snapshots: snapshots, options: selection, now: .now)
        }
        return pair
    }
}

@MainActor
struct MenuItemVisual {
    let title: String
    let image: NSImage?
    let iconTint: NSColor?

    var usageDescription: String?

    init(value: Indicator, pair: DockSnapshot? = nil, countdown: TimeInterval? = nil, provider: (any Provider)?, options: DisplayOptions, appearance: NSAppearance) {
        let singleTitle = value.percent.flatMap { options.showPercent ? (countdown.map(DockSnapshot.countdown) ?? $0.compactUsage + "%") : nil } ?? (value == .warning ? "⚠" : "")
        if let countdown, options.showPercent { usageDescription = "limit reached, resets in " + DockSnapshot.countdown(countdown) }
        let ink = value.percent.map { options.thresholds.color($0) }
        iconTint = provider != nil && !options.showPercent ? ink : nil
        let symbol: NSImage?
        if provider == nil, let percent = value.percent {
            symbol = MenuGauge.image(percent: percent, thresholds: options.thresholds, appearance: appearance)
        } else {
            symbol = NSImage(named: provider?.glyph ?? "UsageTemplate")?.copy() as? NSImage
            symbol?.size = .init(width: 18, height: 18)
            symbol?.isTemplate = true
        }
        guard let pair, pair.session != nil || pair.weekly != nil else {
            title = singleTitle
            image = symbol
            return
        }
        // A full window shows the time to its reset instead of 100%.
        let labels = [(pair.session, pair.sessionLeft), (pair.weekly, pair.weeklyLeft)].map { percent, left in left.map(DockSnapshot.countdown) ?? percent.map { $0.compactUsage + "%" } ?? "–" }
        usageDescription = "5-hour " + labels[0] + ", " + (options.menuWeeklyModel.isEmpty ? "weekly " : options.menuWeeklyModel + " weekly ") + labels[1]
        title = ""
        let light = appearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua
        let foreground: NSColor = light ? .black : .white
        let strings = labels.enumerated().map { index, text in
            NSAttributedString(string: text, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: index == 0 ? 9 : 10, weight: .semibold), .foregroundColor: foreground])
        }
        let width = ceil(strings.map { $0.size().width }.max() ?? 0)
        // Without a provider glyph, two level bars stand beside the two numbers: session on top,
        // week below. A full window (counting down) draws a full bar.
        let levels = [(pair.session, pair.sessionLeft), (pair.weekly, pair.weeklyLeft)].map { percent, left in left != nil ? 100 : percent }
        let bars = provider == nil
        let textX: CGFloat = bars ? 20 : 21
        image = NSImage(size: NSSize(width: textX + width, height: 22), flipped: false) { _ in
            if bars {
                for (level, middle) in zip(levels, [CGFloat(15.5), 6]) {
                    MenuGauge.drawBar(percent: level ?? 0, in: NSRect(x: 1, y: middle - 1.6, width: 14, height: 3.2), color: foreground.withAlphaComponent(level == nil ? 0.5 : 1))
                }
            } else {
                let rect = NSRect(x: 0, y: 2, width: 18, height: 18)
                symbol?.draw(in: rect)
                if symbol?.isTemplate == true { foreground.setFill(); rect.fill(using: .sourceAtop) }
            }
            for (index, string) in strings.enumerated() {
                string.draw(at: NSPoint(x: textX + (width - string.size().width) / 2, y: index == 0 ? 10 : -1))
            }
            return true
        }
        image?.isTemplate = true
    }
}
