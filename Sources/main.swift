// usage-ring — Claude plan usage as two rings in the menu bar.
//
// Outer ring: the 5-hour window. Inner ring: the 7-day limit. Click for the exact
// figures and reset times. Data comes from GET /api/oauth/usage, the endpoint Claude
// Code's /usage reads, with Claude Code's OAuth token from the login keychain.
//
// Refreshes on events, never on a timer loop: at launch, when Claude Code writes its
// session files (~/.claude/projects), when the menu opens, on wake, and at each reset.
//
// Notifies once per window as either limit reaches 25, 50, 75 and 90%.

import AppKit
import CoreServices
import UserNotifications

// ---- data -------------------------------------------------------------------

struct Limit { let percent: Double; let resetsAt: Date? }
struct Usage { let fiveHour: Limit?; let sevenDay: Limit? }

enum UsageError: Error {
    case noToken, expired, http(Int), offline

    var text: String {
        switch self {
        case .noToken: return "No Claude Code login in the keychain"
        case .expired: return "Token expired: open Claude Code to renew it"
        case .http(let c): return "Usage request failed (HTTP \(c))"
        case .offline: return "Usage request failed (offline?)"
        }
    }
}

enum UsageAPI {
    /// Claude Code's access token. Read through /usr/bin/security, which the keychain
    /// item already trusts, so this binary never triggers a keychain prompt. Never
    /// written back: renewing the token is Claude Code's job, and two writers to its
    /// keychain item would race.
    static func token() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = obj["claudeAiOauth"] as? [String: Any] else { return nil }
        return oauth["accessToken"] as? String
    }

    static func fetch(_ done: @escaping (Result<Usage, UsageError>) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            guard let tok = token() else { return done(.failure(.noToken)) }
            var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
            req.timeoutInterval = 10
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            URLSession.shared.dataTask(with: req) { data, resp, _ in
                guard let http = resp as? HTTPURLResponse else { return done(.failure(.offline)) }
                if http.statusCode == 401 { return done(.failure(.expired)) }
                guard http.statusCode == 200, let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return done(.failure(.http(http.statusCode)))
                }
                done(.success(Usage(fiveHour: limit(obj["five_hour"]), sevenDay: limit(obj["seven_day"]))))
            }.resume()
        }
    }

    private static func limit(_ v: Any?) -> Limit? {
        guard let d = v as? [String: Any], let u = d["utilization"] as? Double else { return nil }
        return Limit(percent: u, resetsAt: (d["resets_at"] as? String).flatMap(date))
    }

    /// "2026-09-27T04:20:00.319035+00:00". ISO8601DateFormatter takes at most
    /// millisecond fractions, so the fraction is dropped.
    private static func date(_ s: String) -> Date? {
        let plain = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: plain)
    }
}

// ---- icon -------------------------------------------------------------------

/// Two concentric rings, filled clockwise from twelve o'clock. A template image, so
/// the menu bar tints it for light and dark: the track is drawn faint, the fill solid.
func ringImage(outer: Double?, inner: Double?) -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
        let c = NSPoint(x: rect.midX, y: rect.midY)
        func ring(radius: CGFloat, percent: Double?) {
            let width: CGFloat = 2.2
            let track = NSBezierPath()
            track.appendArc(withCenter: c, radius: radius, startAngle: 0, endAngle: 360)
            track.lineWidth = width
            NSColor.black.withAlphaComponent(0.25).setStroke()
            track.stroke()
            guard let p = percent, p > 0 else { return }
            let arc = NSBezierPath()
            arc.appendArc(withCenter: c, radius: radius, startAngle: 90,
                          endAngle: 90 - 360 * CGFloat(min(p, 100) / 100), clockwise: true)
            arc.lineWidth = width
            NSColor.black.setStroke()
            arc.stroke()
        }
        ring(radius: 7.5, percent: outer)
        ring(radius: 4.2, percent: inner)
        return true
    }
    img.isTemplate = true
    return img
}

// ---- file events --------------------------------------------------------------

/// Calls back when anything under `path` changes. Claude Code appends to its session
/// transcripts as it works, so a change there means usage has moved.
final class Watcher {
    private let onChange: () -> Void
    private var stream: FSEventStreamRef?

    init(path: String, onChange: @escaping () -> Void) {
        self.onChange = onChange
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, _, _, _, _ in
            Unmanaged<Watcher>.fromOpaque(info!).takeUnretainedValue().onChange()
        }
        stream = FSEventStreamCreate(nil, cb, &ctx, [path] as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 5.0,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, .main)
            FSEventStreamStart(stream)
        }
    }
}

// ---- alerts --------------------------------------------------------------------

/// The last threshold announced for one limit, and the window it belongs to.
struct AlertState: Codable, Equatable {
    var level: Int
    var resetsAt: Date?

    static let thresholds = [25, 50, 75, 90]

    /// The state after seeing `limit`, and whether a new threshold was reached. A jump
    /// over several thresholds is one alert.
    func next(_ limit: Limit) -> (state: AlertState, alert: Bool) {
        let reached = Self.thresholds.last { Double($0) <= limit.percent } ?? 0
        // The same window's reset time varies by a second or so between responses.
        let sameWindow: Bool
        if let old = resetsAt, let new = limit.resetsAt {
            sameWindow = abs(new.timeIntervalSince(old)) < 600
        } else {
            sameWindow = resetsAt == limit.resetsAt
        }
        let before = sameWindow ? level : 0
        return (AlertState(level: max(before, reached), resetsAt: limit.resetsAt), reached > before)
    }
}

/// Posts to Notification Center. Needs the app bundle: macOS refuses notifications
/// from a bare executable.
final class Alerts: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()

    func start() {
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { ok, err in
            if !ok { logError("notifications not allowed\(err.map { ": \($0.localizedDescription)" } ?? "")") }
        }
    }

    func check(_ key: String, _ name: String, _ limit: Limit?) {
        guard let limit else { return }
        let defaults = UserDefaults.standard
        let old = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(AlertState.self, from: $0) }
            ?? AlertState(level: 0, resetsAt: nil)
        let (new, alert) = old.next(limit)
        let save = { if new != old { defaults.set(try? JSONEncoder().encode(new), forKey: key) } }
        guard alert else { return save() }
        let note = UNMutableNotificationContent()
        note.title = "Claude \(name) usage at \(Int(limit.percent.rounded(.down)))%"
        if let r = limit.resetsAt { note.body = "Resets \(resetText(r))" }
        note.sound = .default
        center.add(UNNotificationRequest(identifier: key, content: note, trigger: nil)) { err in
            // Unsaved on failure, so the next refresh tries again.
            if let err { logError("notification failed: \(err.localizedDescription)") } else { save() }
        }
    }

    /// Show the banner even while the menu is open.
    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .list, .sound])
    }
}

func resetText(_ r: Date) -> String {
    Calendar.current.isDateInToday(r)
        ? r.formatted(date: .omitted, time: .shortened)
        : r.formatted(.dateTime.weekday(.abbreviated).hour().minute())
}

func logError(_ s: String) {
    FileHandle.standardError.write(Data("usage-ring: \(s)\n".utf8))
}

// ---- menu bar -----------------------------------------------------------------

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private let fiveLine = NSMenuItem(title: "5-hour: …", action: nil, keyEquivalent: "")
    private let weekLine = NSMenuItem(title: "Weekly: …", action: nil, keyEquivalent: "")
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let alerts = Alerts()
    private var watcher: Watcher?
    private var resetTimer: Timer?
    private var lastFetch = Date.distantPast
    private var pending: DispatchWorkItem?
    private var inFlight = false

    /// Session files change many times a minute while Claude works; one request a
    /// minute is plenty for a gauge. Opening the menu is allowed sooner.
    private let minInterval: TimeInterval = 60
    private let menuInterval: TimeInterval = 10

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.image = ringImage(outer: nil, inner: nil)
        for line in [fiveLine, weekLine, statusLine] { line.isEnabled = false }
        menu.addItem(fiveLine)
        menu.addItem(weekLine)
        menu.addItem(.separator())
        menu.addItem(statusLine)
        menu.addItem(NSMenuItem(title: "Refresh", action: #selector(refreshNow), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q"))
        for i in menu.items where i.action != nil { i.target = self }
        menu.delegate = self
        item.menu = menu
        alerts.start()

        let projects = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects").path
        watcher = Watcher(path: projects) { [weak self] in self?.request(within: self?.minInterval ?? 60) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.request(within: 0) }
        request(within: 0)
    }

    func menuWillOpen(_ menu: NSMenu) { request(within: menuInterval) }

    @objc private func refreshNow() { request(within: 0) }
    @objc private func quit() { NSApp.terminate(nil) }

    /// Fetch now if the last fetch is at least `interval` old, otherwise once when it
    /// is. Bursts of events collapse into one request.
    private func request(within interval: TimeInterval) {
        let wait = lastFetch.addingTimeInterval(interval).timeIntervalSinceNow
        if wait <= 0 { fetch(); return }
        guard pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.pending = nil; self?.fetch() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
    }

    private func fetch() {
        guard !inFlight else { return }
        inFlight = true
        lastFetch = Date()
        UsageAPI.fetch { [weak self] result in
            DispatchQueue.main.async {
                self?.inFlight = false
                self?.show(result)
            }
        }
    }

    private func show(_ result: Result<Usage, UsageError>) {
        switch result {
        case .success(let u):
            item.button?.image = ringImage(outer: u.fiveHour?.percent, inner: u.sevenDay?.percent)
            fiveLine.title = line("5-hour", u.fiveHour)
            weekLine.title = line("Weekly", u.sevenDay)
            item.button?.toolTip = "Claude: 5-hour \(pct(u.fiveHour)) · weekly \(pct(u.sevenDay))"
            statusLine.title = "Updated " + Date().formatted(date: .omitted, time: .shortened)
            scheduleReset(u)
            alerts.check("alert.fiveHour", "5-hour", u.fiveHour)
            alerts.check("alert.sevenDay", "weekly", u.sevenDay)
        case .failure(let e):
            // Keep the last good rings; a failed refresh says so in the menu.
            statusLine.title = e.text
            logError(e.text)
        }
    }

    /// Fetch again just after the next reset, when a ring drops back to empty.
    private func scheduleReset(_ u: Usage) {
        resetTimer?.invalidate()
        let next = [u.fiveHour?.resetsAt, u.sevenDay?.resetsAt].compactMap { $0 }
            .filter { $0 > Date() }.min()
        guard let next else { return }
        resetTimer = Timer.scheduledTimer(withTimeInterval: next.timeIntervalSinceNow + 5, repeats: false) {
            [weak self] _ in self?.request(within: 0)
        }
    }

    private func pct(_ l: Limit?) -> String { l.map { "\(Int($0.percent.rounded()))%" } ?? "–" }

    private func line(_ name: String, _ l: Limit?) -> String {
        guard let l else { return "\(name): no data" }
        guard let r = l.resetsAt else { return "\(name): \(pct(l))" }
        return "\(name): \(pct(l)) · resets \(resetText(r))"
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = App()
app.delegate = delegate
app.run()
