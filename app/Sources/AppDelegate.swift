import AppKit
import SwiftUI
import QuartzCore
import Combine

private final class UsageWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let services = AppServices()
    private var welcome: NSWindow?
    private let store = UsageStore(saved: .standard)
    let preferences = DisplayPreferences(defaults: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil ? .standard : UserDefaults(suiteName: "ai.aiusagemenu.tests.display")!)
    var statusItemCount: Int { items.count }
    private(set) var items: [String: NSStatusItem] = [:]
    let popover = NSPopover()
    private let panelNavigation = Navigation()
    private let windowNavigation = Navigation()
    private var sessionFrame: NSRect?
    private var window: NSWindow?
    private var settingsWindow: NSWindow?
    private var updateWindow: NSWindow?
    private var analyticsWindow: NSWindow?
    private let tokens = TokenStats()
    let attention = AttentionMonitor()
    private var attentionWatch: AnyCancellable?
    private var appearance: NSKeyValueObservation?
    private var eventMonitor: Any?
    private let dockTile = DockTileController()
    private var panelID: String?

    static func main() {
        let application = NSApplication.shared
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            // One owner across Debug and Release, including simultaneous launches.
            let support = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/AI Usage Menu")
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let lock = Darwin.open(support.appendingPathComponent("instance.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
            if lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) != 0 {
                Darwin.close(lock)
                DistributedNotificationCenter.default().postNotificationName(.init("ai.aiusagemenu.reopen"), object: nil, userInfo: nil, deliverImmediately: true)
                return
            }
        }
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        applyActivation()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(reopenExisting), name: .init("ai.aiusagemenu.reopen"), object: nil)
        installMenus()
        popover.behavior = .transient
        popover.delegate = self
        appearance = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self else { return }
                self.preferences.objectWillChange.send()
                self.applyTheme()
                self.updateDisplays()
            }
        }
        preferences.changed = { [weak self] in self?.applyPreferences() }
        store.readingChanged = { [weak self] in self?.updateDisplays() }
        store.onChange = { [weak self] in self?.updateDisplays(); if let self { self.services.evaluate(self.store, health: self.preferences.options.thresholds) } }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            self?.handle(event) == true ? nil : event
        }
        applyPreferences()
        services.showUpdate = { [weak self] in self?.showUpdateWindow() }
        services.showWhatsNew = { [weak self] version, notes in self?.showWhatsNew(version: version, notes: notes) }
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            services.start()
            store.start(minutes: preferences.options.refreshMinutes)
            // A full window counts down to its reset in the menu bar and the Dock; redraw each minute.
            let tick = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDisplays() }
            }
            tick.tolerance = 5
            RunLoop.main.add(tick, forMode: .common)
            // Token analytics read only new transcript lines, so a read every few minutes is cheap.
            tokens.refresh()
            let tokenTick = Timer(timeInterval: 300, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tokens.refresh(ifOlderThan: 240) }
            }
            tokenTick.tolerance = 30
            RunLoop.main.add(tokenTick, forMode: .common)
            attention.start()
            // The list changes on the main thread, so the menu bar count is redrawn right away.
            attentionWatch = attention.$waiting.dropFirst().removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.updateDisplays() }
            }
            if !UserDefaults.standard.bool(forKey: "onboardingComplete") { showWelcome() }
            else if preferences.options.placement == .hidden { showSettings() }
        }
    }

    private func showWelcome() {
        let view = Onboarding(store: store, services: services, preferences: preferences) { [weak self] in
            UserDefaults.standard.set(true, forKey: "onboardingComplete")
            self?.welcome?.close()
            self?.welcome = nil
            if self?.preferences.options.placement == .hidden { self?.showSettings() }
        }
        let w = NSWindow(contentViewController: NSHostingController(rootView: view))
        w.title = "Welcome to AI Usage Menu"
        w.styleMask = [.titled]
        w.appearance = preferences.options.theme.appearance
        w.isReleasedWhenClosed = false
        w.center()
        welcome = w
        NSApp.activate(ignoringOtherApps: true)
        w.makeKeyAndOrderFront(nil)
    }

    private func applyActivation() {
        // A test run hosts this app; it must never put an icon in the Dock or the menu bar
        // (test runs left a column of stale Dock tiles on 2026-11-23).
        let testing = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let target: NSApplication.ActivationPolicy = testing ? .prohibited : wantedActivation
        if NSApp.activationPolicy() != target { NSApp.setActivationPolicy(target) }
    }

    /// What the Dock setting asks for: a Dock icon (.regular) or menu bar only (.accessory).
    var wantedActivation: NSApplication.ActivationPolicy {
        preferences.options.placement.showsDock ? .regular : .accessory
    }

    private func applyTheme() {
        let theme = preferences.options.theme.appearance
        popover.appearance = theme ?? NSApp.effectiveAppearance
        popover.contentViewController?.view.appearance = popover.appearance
        window?.appearance = theme
        settingsWindow?.appearance = theme
        analyticsWindow?.appearance = theme
    }

    private func applyPreferences() {
        applyActivation()
        applyTheme()
        store.setInterval(minutes: preferences.options.refreshMinutes)
        store.setDisabled(preferences.options.disabled)
        if !preferences.options.placement.showsMenu { popover.performClose(nil) }
        updateDisplays()
    }

    private func updateDisplays() {
        updateItems()
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            dockTile.update(store: store, options: preferences.options)
        }
    }

    private func updateItems() {
        let options = preferences.options
        let separate = options.separateItems && !store.displayProviders.isEmpty
        let keys = !options.placement.showsMenu ? [] : (separate ? store.displayProviders.map(\.id) : ["auto"])
        // AppKit inserts new status items on the left. Recreate the group when
        // membership changes so enabling a provider restores the tab order.
        if Set(items.keys) != Set(keys) {
            if popover.isShown { popover.performClose(nil) }
            for item in items.values { NSStatusBar.system.removeStatusItem(item) }
            items.removeAll()
        }
        for key in keys.reversed() {
            let item = items[key] ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            items[key] = item
            guard let button = item.button else { continue }
            button.target = self
            button.action = #selector(openPanel(_:))
            let provider = store.providers.first { $0.id == key }
            let value = store.menuValue(key, options: options)
            let pair = options.twoMenuNumbers && options.showPercent ? store.menuPair(key, options: options) : nil
            let visual = MenuItemVisual(value: value, pair: pair, countdown: pair == nil ? store.menuCountdown(value, options: options) : nil, provider: provider, options: options, appearance: button.effectiveAppearance)
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
            // Sessions waiting on the user show as a count next to the usage.
            let waiting = attention.waiting.count
            if waiting > 0 {
                let title = NSMutableAttributedString(string: visual.title.isEmpty ? "" : visual.title + " ",
                                                      attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                                                                   .foregroundColor: NSColor.labelColor])
                title.append(NSAttributedString(string: "● \(waiting)", attributes: [.foregroundColor: NSColor.systemOrange,
                                                                                     .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold)]))
                button.attributedTitle = title
            } else {
                button.title = visual.title
            }
            button.image = visual.image
            button.contentTintColor = visual.iconTint
            button.imagePosition = visual.title.isEmpty && waiting == 0 ? .imageOnly : .imageLeading
            // With one combined item, name the provider the user picked so a warning is never ambiguous.
            let named = provider ?? store.providers.first { $0.id == options.menuProvider }
            let unavailable = value == .warning ? "couldn't read usage, open the menu for details" : "Usage unavailable"
            let description = (named?.displayName ?? "AI Usage Menu") + ", " + (visual.usageDescription ?? (value.percent.map { $0.compactUsage + " percent used" } ?? unavailable))
            let shownID = provider?.id ?? (value.percent != nil ? store.enabled.first { $0.glyph == { if case let .value(_, g) = value { return g }; return "" }() }?.id : nil)
            let stale = shownID.flatMap { id in store.snapshots[id].map { $0.isStale(providerID: id, at: .now) } } ?? false
            let staleNote = stale ? ", from the last Codex session" : ""
            let waitingNote = waiting > 0 ? ", \(waiting) Claude session\(waiting == 1 ? "" : "s") waiting on you" : ""
            button.setAccessibilityLabel(description + staleNote + waitingNote)
            button.toolTip = description + staleNote + waitingNote
            button.wantsLayer = true
            let pulse = key == "auto" ? !store.active.isEmpty : store.active.contains(key)
            if pulse && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                if button.layer?.animation(forKey: "reading") == nil {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 1; fade.toValue = 0.65; fade.duration = 0.7; fade.autoreverses = true; fade.repeatCount = .infinity
                    button.layer?.add(fade, forKey: "reading")
                }
            } else { button.layer?.removeAnimation(forKey: "reading") }
        }
    }

    private func usage(_ navigation: Navigation) -> NSHostingController<UsageView> {
        let inPopover = navigation === panelNavigation
        let controller = NSHostingController(rootView: UsageView(store: store, preferences: preferences, navigation: navigation, settings: { [weak self] in self?.showSettings() }, close: { [weak self] in
            guard let self else { return }
            if navigation === panelNavigation { popover.performClose(nil) } else { window?.close() }
        }, fitsContent: inPopover, updates: services.updates, openUpdate: { [weak self] in self?.showUpdateWindow() },
           tokens: tokens, openAnalytics: { [weak self] in self?.showAnalytics() }, attention: attention))
        // The popover follows the view's size, so short tabs and messages leave no empty block.
        if inPopover { controller.sizingOptions = [.preferredContentSize] }
        return controller
    }

    @objc private func openPanel(_ sender: NSStatusBarButton) {
        let id = items.first { $0.value.button === sender }?.key ?? "auto"
        if popover.isShown {
            let same = panelID == id
            popover.performClose(nil)
            if same { return }
        }
        panelID = id
        if id != "auto" { panelNavigation.select(id) }
        else if case let .value(_, glyph) = store.menuValue("auto", options: preferences.options), let winner = store.enabled.first(where: { $0.glyph == glyph }) { panelNavigation.select(winner.id) }
        store.opened()
        tokens.refresh(ifOlderThan: 60)
        popover.contentViewController = usage(panelNavigation)
        popover.contentViewController?.view.appearance = popover.appearance
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) { popover.contentViewController = nil; panelID = nil }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let welcome { welcome.makeKeyAndOrderFront(nil); return true }
        if !preferences.options.placement.showsDock { showSettings(); return true }
        store.opened()
        if window == nil {
            let w = UsageWindow(contentRect: .init(x: 0, y: 0, width: 390, height: 525), styleMask: [.borderless,.resizable], backing: .buffered, defer: false)
            w.minSize = .init(width: 380, height: 455)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.title = "AI Usage Menu"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.appearance = preferences.options.theme.appearance
            w.isRestorable = false
            window = w
        }
        if window?.contentViewController == nil { window?.contentViewController = usage(windowNavigation) }
        window?.contentView?.wantsLayer = true
        window?.contentView?.layer?.cornerRadius = 18
        window?.contentView?.layer?.masksToBounds = true
        if let window, !window.isVisible {
            position(window, previous: sessionFrame)
        }
        window?.makeKeyAndOrderFront(nil)
        return true
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        if let window, window.isVisible { position(window, previous: window.frame) }
    }

    private func position(_ window: NSWindow, previous: NSRect?) {
        let screens = NSScreen.screens
        guard let active = screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main else { return }
        let frame = Self.windowFrame(previous: previous, visibleFrames: screens.map(\.visibleFrame), active: active.visibleFrame)
        if window.frame != frame { window.setFrame(frame, display: true) }
    }

    static func windowFrame(previous: NSRect?, visibleFrames: [NSRect], active: NSRect) -> NSRect {
        let previousScreen = previous.flatMap { frame in
            visibleFrames.filter { $0.intersects(frame) }.max {
                $0.intersection(frame).area < $1.intersection(frame).area
            }
        }
        let area = previousScreen ?? active
        let size = previous?.size ?? NSSize(width: 390, height: 525)
        let width = min(size.width, area.width), height = min(size.height, area.height)
        let center = NSPoint(x: area.midX - width / 2, y: area.midY - height / 2)
        let origin = previousScreen == nil ? center : previous?.origin ?? center
        return NSRect(x: max(area.minX, min(origin.x, area.maxX - width)),
                      y: max(area.minY, min(origin.y, area.maxY - height)), width: width, height: height)
    }

    func windowWillClose(_ notification: Notification) {
        if let w = notification.object as? NSWindow, w === window { sessionFrame = w.frame; w.contentViewController = nil }
    }

    /// The TypeFire-style update window: version, bullet notes, one button to install and relaunch.
    @objc func showUpdateWindow() {
        guard let available = services.updates.available else { services.checkUpdates(); return }
        popover.performClose(nil)
        presentUpdate(UpdateWindowView(mode: .available, version: available.version, notes: available.notes, ready: available.ready,
                                       install: { [weak self] in self?.updateWindow?.close(); self?.services.updates.install() },
                                       close: { [weak self] in self?.updateWindow?.close() }), title: "Update AI Usage Menu")
    }

    func showWhatsNew(version: String, notes: [String]) {
        presentUpdate(UpdateWindowView(mode: .whatsNew, version: version, notes: notes, close: { [weak self] in self?.updateWindow?.close() }),
                      title: "What's New in AI Usage Menu")
    }

    private func presentUpdate(_ view: UpdateWindowView, title: String) {
        updateWindow?.close()
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.title = title
        window.styleMask = [.titled, .closable]
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(named: "background")
        window.appearance = preferences.options.theme.appearance
        window.isReleasedWhenClosed = false
        window.center()
        updateWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The Token Analytics window: lifetime, weekly and daily tokens, a calendar, time-of-day patterns and more.
    @objc func showAnalytics() {
        popover.performClose(nil)
        tokens.refresh(ifOlderThan: 30)
        if analyticsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: AnalyticsView(stats: tokens)))
            w.title = "Token Analytics"
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            w.titlebarAppearsTransparent = true
            w.backgroundColor = NSColor(named: "background")
            w.appearance = preferences.options.theme.appearance
            w.isReleasedWhenClosed = false
            w.setContentSize(NSSize(width: 1000, height: 800))
            w.center()
            // Restores the last size and position, if there is one.
            w.setFrameAutosaveName("TokenAnalytics")
            analyticsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        analyticsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showSettings() {
        if let welcome { welcome.makeKeyAndOrderFront(nil); return }
        services.syncLogin()
        popover.performClose(nil)
        if settingsWindow == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: DisplaySettings(preferences: preferences, store: store, services: services, attention: attention)))
            w.appearance = preferences.options.theme.appearance
            w.titlebarAppearsTransparent = true
            w.backgroundColor = NSColor(named: "background")
            w.title = "AI Usage Menu Settings"
            w.styleMask = [.titled,.closable]
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func handle(_ event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift],
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            showAnalytics()
            return true
        }
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch event.charactersIgnoringModifiers {
            case "w":
                if popover.isShown { popover.performClose(nil) }
                else if let window, event.window === window { window.close() }
                else { return false }
            case "r": refresh()
            case ",": showSettings()
            case "q": NSApp.terminate(nil)
            default: return false
            }
            return true
        }
        let panel = popover.isShown && event.window === popover.contentViewController?.view.window
        guard panel || (window != nil && event.window === window) else { return false }
        let navigation = panel ? panelNavigation : windowNavigation
        switch event.keyCode {
        case 53:
            if panel { popover.performClose(nil) }
            else { window?.close() }
        case 123, 124:
            let ids = store.enabled.map(\.id)
            guard !ids.isEmpty else { return false }
            let i = ids.firstIndex(of: navigation.provider) ?? 0
            navigation.select(ids[(i + (event.keyCode == 124 ? 1 : ids.count - 1)) % ids.count])
        default: return false
        }
        return true
    }

    @objc private func reopenExisting() {
        NSApp.activate(ignoringOtherApps: true)
        _ = applicationShouldHandleReopen(NSApp, hasVisibleWindows: false)
    }
    @objc func refresh() { store.refreshAll(); tokens.refresh() }
    @objc func reportBug() { NSWorkspace.shared.open(AppLinks.bugReport) }
    @objc func requestFeature() { NSWorkspace.shared.open(AppLinks.featureRequest) }
    @objc func typeFire() { NSWorkspace.shared.open(URL(string: "https://typefire.app")!) }
    @objc private func pickDockProvider(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { preferences.options.dockProvider = id }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let available = store.displayProviders
        let selected = available.contains { $0.id == preferences.options.dockProvider } ? preferences.options.dockProvider : "auto"
        for (id, title) in [("auto", "Auto")] + available.map({ ($0.id, $0.displayName) }) {
            let item = menu.addItem(withTitle: title, action: #selector(pickDockProvider(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = id == selected ? .on : .off
        }
        menu.addItem(.separator())
        if let available = services.updates.available {
            menu.addItem(withTitle: "Update to \(available.version)…", action: #selector(showUpdateWindow), keyEquivalent: "").target = self
        }
        for (name, action) in [("Token Analytics…", #selector(showAnalytics)), ("Refresh", #selector(refresh)), ("Settings…", #selector(showSettings)), ("Quit", #selector(NSApplication.terminate(_:)))] {
            menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = name == "Quit" ? NSApp : self
        }
        return menu
    }
    private func installMenus() {
        let main = NSMenu()
        let menu = NSMenu(title: "AI Usage Menu")
        let root = NSMenuItem()
        root.submenu = menu
        main.addItem(root)
        menu.addItem(withTitle: "About AI Usage Menu", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "").target = NSApp
        menu.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: "Token Analytics…", action: #selector(showAnalytics), keyEquivalent: "A").target = self
        menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Report a Bug…", action: #selector(reportBug), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Request a Feature…", action: #selector(requestFeature), keyEquivalent: "").target = self
        menu.addItem(withTitle: "From the makers of TypeFire", action: #selector(typeFire), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit AI Usage Menu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
        // Standard Edit and Window menus so Cmd+C, Cmd+A and Cmd+W work in every window.
        // Their items have no target, so they go to whichever window or text view is focused.
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        main.addItem(editItem)
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        let windowItem = NSMenuItem()
        windowItem.submenu = window
        main.addItem(windowItem)
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }
    func applicationWillTerminate(_ notification: Notification) {
        store.stop()
        attention.stop()
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }
}

private extension CGRect { var area: CGFloat { isNull ? 0 : width * height } }
