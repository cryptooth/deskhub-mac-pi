import AppKit
import EventKit
import Foundation

/// Step 4 of NATIVE_PLAN.md: the hub's calendar comes from Calendar.app (EventKit),
/// so every account added on the Mac (iCloud, Google, Exchange, subscriptions) shows
/// up with no feed links or app passwords. ICS/CalDAV feeds still set up in
/// config.toml keep working: Python's `events` message is merged in, not dropped.
@MainActor
final class MacCalendar {
    static let shared = MacCalendar()

    enum Access: Equatable { case unknown, granted, denied }
    private(set) var access: Access = .unknown
    var onAccess: ((Access) -> Void)?

    private let store = EKEventStore()
    private var feedEvents: [[String: Any]] = []    // from Python's ICS / CalDAV feeds
    private var days = 7                             // [calendar] days, as Python reports it
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    private static let maxEvents = 16                // what the hub keeps

    func start() {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: granted()
        case .notDetermined: requestAccess()
        default: setAccess(.denied)
        }
    }

    /// Ask again (Settings button); macOS only shows its prompt the first time.
    func requestAccess() {
        store.requestFullAccessToEvents { ok, _ in
            Task { @MainActor in ok ? self.granted() : self.setAccess(.denied) }
        }
    }

    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
            NSWorkspace.shared.open(url)
        }
    }

    private func setAccess(_ a: Access) {
        access = a
        onAccess?(a)
    }

    private func granted() {
        guard access != .granted else { return }
        setAccess(.granted)
        HubBridge.shared.own("events") { data in
            Task { @MainActor in MacCalendar.shared.mergePython(data) }
        }
        HubBridge.shared.onReady { Task { @MainActor in MacCalendar.shared.send() } }
        NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { _ in
            Task { @MainActor in MacCalendar.shared.sendSoon() }
        }
        // Events end and new days start: refresh every few minutes too.
        timer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { _ in
            Task { @MainActor in MacCalendar.shared.send() }
        }
        send()
    }

    private func mergePython(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        feedEvents = obj["events"] as? [[String: Any]] ?? []
        if let d = obj["days"] as? Int, d > 0 { days = d }
        send()
    }

    /// Calendar.app saves in bursts: wait a moment so one edit sends one message.
    private func sendSoon() {
        pending?.cancel()
        let w = DispatchWorkItem { Task { @MainActor in MacCalendar.shared.send() } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: w)
    }

    func send() {
        guard access == .granted else { return }
        var events = feedEvents + macEvents()
        events.sort {
            let a = ($0["start"] as? Int) ?? 0, b = ($1["start"] as? Int) ?? 0
            if a != b { return a < b }
            return ($0["all_day"] as? Bool ?? false) && !($1["all_day"] as? Bool ?? false)   // all-day first
        }
        HubBridge.shared.send(json: ["type": "events", "events": Array(events.prefix(Self.maxEvents)), "days": days])
    }

    private func macEvents() -> [[String: Any]] {
        let now = Date()
        let start = Calendar.current.date(byAdding: .day, value: -1, to: now)!
        let stop = Calendar.current.date(byAdding: .day, value: days, to: now)!
        let pred = store.predicateForEvents(withStart: start, end: stop, calendars: nil)
        return store.events(matching: pred).compactMap { ev -> [String: Any]? in
            guard ev.status != .canceled, ev.endDate > now else { return nil }
            if let me = ev.attendees?.first(where: { $0.isCurrentUser }), me.participantStatus == .declined { return nil }
            var s = Int(ev.startDate.timeIntervalSince1970), e = Int(ev.endDate.timeIntervalSince1970)
            if ev.isAllDay {
                // Same as the ICS feeds: all-day events as local midnights.
                s = Int(Calendar.current.startOfDay(for: ev.startDate).timeIntervalSince1970)
                e = max(e, s + 86400)
            }
            return [
                "title": MacStats.ascii(ev.title?.isEmpty == false ? ev.title! : "(no title)", 78),
                "loc": MacStats.ascii(ev.location ?? "", 62),
                "cal": MacStats.ascii(ev.calendar.title, 30),
                "start": s,
                "end": e,
                "all_day": ev.isAllDay,
                "color": Self.hex(ev.calendar.color),
            ]
        }
    }

    private static func hex(_ c: NSColor?) -> String {
        guard let c = c?.usingColorSpace(.sRGB) else { return "#7c9cff" }
        return String(format: "#%02x%02x%02x", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }
}
