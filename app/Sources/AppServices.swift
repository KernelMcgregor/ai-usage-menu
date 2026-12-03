import SwiftUI
import Security
import ServiceManagement
import UserNotifications

@MainActor
final class AppServices: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    @Published private(set) var loginNote = ""
    @Published private(set) var showNotificationSettings = true
    @Published private(set) var alertsNote = ""
    @Published private(set) var requestingAlerts = false
    var updatesConfigured: Bool { Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String != nil }
    @Published private(set) var login = false
    @Published private(set) var alerts = UserDefaults.standard.bool(forKey: "usageAlerts")
    /// Daily update checks are on unless the user turned them off.
    @Published private(set) var automatic = UserDefaults.standard.object(forKey: "automaticUpdates") as? Bool ?? true
    let updates = UpdateService()
    /// Opens the update window (from the notification, the banner or the Dock menu).
    var showUpdate: (() -> Void)?
    /// Shows "What's new" after the app was updated.
    var showWhatsNew: ((String, [String]) -> Void)?
    private let center = UNUserNotificationCenter.current()

    func start() {
        center.delegate = self
        syncLogin()
        updates.onFound = { [weak self] found in self?.notifyUpdate(found) }
        if updatesConfigured { updates.setAutomatic(automatic) }
        announceIfUpdated()
    }

    /// One notification per version. If notifications are off, the banner and red dot still show it.
    private func notifyUpdate(_ found: UpdateService.Available) {
        let content = UNMutableNotificationContent()
        content.title = "AI Usage Menu \(found.version) is available"
        content.body = found.notes.first.map { "What's new: " + $0 } ?? "Click to see what's new and update."
        content.userInfo = ["kind": "update"]
        center.add(.init(identifier: "update-" + found.version, content: content, trigger: nil), withCompletionHandler: nil)
    }

    /// After an update, show the new version's notes once.
    private func announceIfUpdated() {
        let defaults = UserDefaults.standard
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let seen = defaults.string(forKey: "lastVersionSeen")
        defaults.set(current, forKey: "lastVersionSeen")
        guard let seen, seen.compare(current, options: .numeric) == .orderedAscending else { return }
        let notes = ReleaseNotes.bullets(for: current)
        if !notes.isEmpty { showWhatsNew?(current, notes) }
    }

    func syncLogin() {
        let status = SMAppService.mainApp.status
        login = status == .enabled || status == .requiresApproval
        if status == .requiresApproval { loginNote = "Approve AI Usage Menu in Login Items to finish." }
        else if status == .enabled { loginNote = "" }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginNote = ""
        } catch {
            loginNote = enabled ? "macOS couldn’t register this copy. In Login Items, use + to add AI Usage Menu." : "Remove AI Usage Menu from Open at Login in System Settings."
        }
        syncLogin()
    }

    func setAlerts(_ enabled: Bool) {
        guard !requestingAlerts else { return }
        alertsNote = ""
        showNotificationSettings = true
        guard enabled else {
            alerts = false
            UserDefaults.standard.set(false, forKey: "usageAlerts")
            return
        }
        requestingAlerts = true
        Task {
            defer { requestingAlerts = false }
            do {
                // A fresh center value, not the stored property, so older Swift compilers accept the async call.
                alerts = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if !alerts { alertsNote = "Allow notifications for AI Usage Menu in System Settings, then try again." }
            } catch {
                alerts = false
                var code: SecStaticCode?
                let flags = SecCSFlags(rawValue: 0)
                if SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, flags, &code) == errSecSuccess,
                   let code, SecStaticCodeCheckValidity(code, flags, nil) != errSecSuccess {
                    alertsNote = "macOS rejected this build’s notification request. This copy has no valid app signature. Retry with the signed release."
                    showNotificationSettings = false
                } else {
                    let failure = error as NSError
                    alertsNote = "macOS couldn’t authorize notifications (\(failure.domain) \(failure.code)). Check notification access and try again."
                }
            }
            UserDefaults.standard.set(alerts, forKey: "usageAlerts")
        }
    }

    func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }
    func openNotificationSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }

    func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        UserDefaults.standard.set(enabled, forKey: "automaticUpdates")
        if updatesConfigured { updates.setAutomatic(enabled) }
    }

    func checkUpdates() { updates.check() }

    /// Alert levels: the health thresholds (amber, red) unless the user chose custom levels,
    /// so the colors and the notifications always agree by default.
    nonisolated static func alertLevels(defaults: UserDefaults, health: Thresholds) -> [Int] {
        guard defaults.bool(forKey: "customAlertLevels") else { return [health.amber, health.red] }
        return [defaults.object(forKey: "notifyLow") as? Int ?? health.amber,
                defaults.object(forKey: "notifyHigh") as? Int ?? health.red]
    }

    func evaluate(_ store: UsageStore, health: Thresholds = Thresholds()) {
        guard alerts else { return }
        let defaults = UserDefaults.standard
        var ledger = defaults.dictionary(forKey: "usageAlertCycles") as? [String: Double] ?? [:]
        let original = ledger
        let now = Date()
        for provider in store.enabled {
            guard let snapshot = store.snapshots[provider.id] else { continue }
            switch snapshot.state {
            case .ready, .limitReached: break
            default: continue
            }
            for limit in snapshot.limits {
                guard let reset = limit.resetsAt else { continue }
                let thresholds = Self.alertLevels(defaults: defaults, health: health)
                let notices = Self.notices(for: limit, providerID: provider.id, reset: reset, now: now,
                                           thresholds: thresholds, resetsEnabled: defaults.bool(forKey: "notifyResets"), ledger: &ledger)
                for notice in notices { post(notice.id, provider.displayName, notice.body) }
            }
        }
        if original != ledger { defaults.set(ledger, forKey: "usageAlertCycles") }
    }

    /// Reset times within this of each other are one window. Claude Code gives the same reset as
    /// "Sat 7:00 AM", as a cached timestamp (6:59:59) and as "resets in 14h 24m" (6:59), and each one
    /// used to start a new cycle and repeat the alert (Nav, 2026-11-27). Real resets are 5 h or more apart.
    static let sameCycle: TimeInterval = 3600

    static func notices(for limit: LimitWindow, providerID: String, reset: Date, now: Date,
                        thresholds: [Int], resetsEnabled: Bool, ledger: inout [String: Double]) -> [(id: String, body: String)] {
        let key = providerID + "/" + limit.label + "/"
        let cycle = reset.timeIntervalSince1970
        func same(_ stored: Double?, _ value: Double) -> Bool { stored.map { abs($0 - value) < sameCycle } ?? false }
        var result: [(id: String, body: String)] = []
        // A reset is announced once the stored reset time has passed, unless this reading still puts
        // that same reset ahead (the stored time was a minute early).
        if let prior = ledger[key], now.timeIntervalSince1970 >= prior, !same(ledger[key+"reset"], prior),
           !(same(prior, cycle) && now < reset), resetsEnabled {
            result.append((key+"reset", limit.label + " has reset."))
            ledger[key+"reset"] = prior
        }
        guard let percent = limit.percent(at: now) else { return result }
        ledger[key] = cycle
        // Every level crossed this cycle is recorded, and only the highest is announced, so a jump
        // straight to 100% is one notification that says so, not one per level.
        let crossed = thresholds.filter { percent >= Double($0) && !same(ledger[key + String($0)], cycle) }
        for threshold in crossed { ledger[key + String(threshold)] = cycle }
        if let top = crossed.max() {
            let body = percent >= 100 ? "\(limit.label) limit reached." : "\(limit.label) usage reached \(top)%."
            result.append((key + String(top), body))
        }
        return result
    }

    private func post(_ id: String, _ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        center.add(.init(identifier: id, content: content, trigger: nil), withCompletionHandler: nil)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions { [.banner, .list] }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        switch info["kind"] as? String {
        case "update": await MainActor.run { self.showUpdate?() }
        case "attention":
            let cwd = info["cwd"] as? String ?? ""
            await MainActor.run { AttentionMonitor.open(cwd: cwd) }
        default: break
        }
    }

    /// Asks for notification permission for "Input needed" alerts, which work without usage alerts.
    func requestAttentionAlerts() {
        Task {
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
            alertsNote = granted ? "" : "Allow notifications for AI Usage Menu in System Settings so “Input needed” alerts can show."
        }
    }
}

extension ProviderState {
    var detectionLabel: String {
        switch self {
        case .ready, .limitReached: "Found"
        case .signedOut: "Not signed in"
        case .notInstalled: "Not found"
        case .noSessions: "No local sessions"
        case .nonSubscription: "Subscription required"
        case .noLimits: "No usage data"
        case .timedOut: "Read timed out"
        case .failed, .unknownFormat, .unreadable: "Could not read usage"
        }
    }
}
