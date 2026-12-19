import Foundation

/// The [[calendar.feeds]] in config.toml, for calendars that aren't in Calendar.app:
/// ICS links or files, and CalDAV accounts (iCloud) with an app-specific password in
/// the keychain (service "deskhub-caldav"). Ported from calendar_feed.py.
enum CalendarFeeds {
    static let caldavService = "deskhub-caldav"
    static let defaultCalDAV = "https://caldav.icloud.com/"

    /// Events from every feed between `start` and `stop` (blocking: call off the main thread).
    static func events(_ feeds: [[String: Any]], start: Date, stop: Date) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for feed in feeds {
            let name = feed.str("name"), color = feed.str("color", "#7c9cff")
            let kind = feed.str("type", "ics").lowercased()
            do {
                if kind == "caldav" {
                    let user = feed.str("username").trimmingCharacters(in: .whitespaces)
                    guard !user.isEmpty else { continue }
                    guard let pw = Keychain.get(service: caldavService, account: user), !pw.isEmpty else {
                        throw Failure("no app-specific password saved for \(user)")
                    }
                    let url = feed.str("url").trimmingCharacters(in: .whitespaces)
                    let dav = CalDAV(base: url.isEmpty ? defaultCalDAV : url, user: user, password: pw)
                    let wanted = Set(feed.strings("calendars").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
                    for cal in try dav.calendars() where wanted.isEmpty || wanted.contains(cal.name.trimmingCharacters(in: .whitespaces).lowercased()) {
                        for ics in try dav.events(cal.url, start: start, stop: stop) {
                            out += ICS.events(ics, start: start, stop: stop, cal: name.isEmpty ? cal.name : name, color: color)
                        }
                    }
                } else {
                    let src = feed.str("url").trimmingCharacters(in: .whitespaces)
                    guard !src.isEmpty else { continue }
                    out += ICS.events(try load(src), start: start, stop: stop, cal: name, color: color)
                }
            } catch {
                Engine.log("calendar \(name.isEmpty ? kind : name) failed: \(safe(error))", level: "WARNING", "calendar")
            }
        }
        return out
    }

    struct Failure: Error, CustomStringConvertible { let description: String; init(_ d: String) { description = d } }

    /// Error text without secret ICS addresses.
    static func safe(_ e: Error) -> String {
        let s = "\(e)"
        return String(s.replacingOccurrences(of: #"(?:https?|webcal)://([^/\s'"]+)\S*"#, with: "$1", options: .regularExpression).prefix(200))
    }

    static func load(_ src: String) throws -> String {
        if src.hasPrefix("http://") || src.hasPrefix("https://") || src.hasPrefix("webcal://") {
            let u = src.hasPrefix("webcal://") ? "https://" + src.dropFirst("webcal://".count) : src
            guard let url = URL(string: u) else { throw Failure("bad address") }
            var req = URLRequest(url: url, timeoutInterval: 20)
            req.setValue("deskhub", forHTTPHeaderField: "User-Agent")
            guard let (d, status) = HTTP.sync(req) else { throw Failure("no answer") }
            guard status == 200 else { throw Failure("HTTP \(status)") }
            return String(decoding: d, as: UTF8.self)
        }
        return try String(contentsOfFile: NSString(string: src).expandingTildeInPath, encoding: .utf8)
    }
}

// MARK: - CalDAV (the few requests a calendar list and a time range need)

struct CalDAV {
    let base: String, user: String, password: String

    private func request(_ url: URL, _ method: String, depth: String, _ body: String) throws -> (Data, URL) {
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = method
        req.setValue(depth, forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Basic " + Data("\(user):\(password)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.httpBody = Data(body.utf8)
        let sem = DispatchSemaphore(value: 0)
        var result: (Data, URL)?
        var status = 0
        URLSession.shared.dataTask(with: req) { d, r, _ in
            status = (r as? HTTPURLResponse)?.statusCode ?? 0
            if let d, let u = r?.url { result = (d, u) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 35)
        if status == 401 { throw CalendarFeeds.Failure("the server rejected the user name or app-specific password") }
        guard let result, status == 207 || status == 200 else { throw CalendarFeeds.Failure("HTTP \(status)") }
        return result
    }

    private func href(_ xml: Data, inside prop: String, from url: URL) -> URL? {
        let doc = try? XMLDocument(data: xml)
        let node = try? doc?.nodes(forXPath: "//*[local-name()='\(prop)']/*[local-name()='href']").first
        return node?.stringValue.flatMap { URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: url)?.absoluteURL }
    }

    func calendars() throws -> [(name: String, url: URL)] {
        guard let root = URL(string: base) else { throw CalendarFeeds.Failure("bad CalDAV address") }
        let (d1, u1) = try request(root, "PROPFIND", depth: "0",
            #"<?xml version="1.0"?><d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>"#)
        guard let principal = href(d1, inside: "current-user-principal", from: u1) else { throw CalendarFeeds.Failure("no CalDAV principal") }
        let (d2, u2) = try request(principal, "PROPFIND", depth: "0",
            #"<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><c:calendar-home-set/></d:prop></d:propfind>"#)
        guard let home = href(d2, inside: "calendar-home-set", from: u2) else { throw CalendarFeeds.Failure("no calendar home") }
        let (d3, u3) = try request(home, "PROPFIND", depth: "1",
            #"<?xml version="1.0"?><d:propfind xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"><d:prop><d:displayname/><d:resourcetype/><c:supported-calendar-component-set/></d:prop></d:propfind>"#)
        let doc = try XMLDocument(data: d3)
        var out: [(String, URL)] = []
        for r in try doc.nodes(forXPath: "//*[local-name()='response']") {
            let isCal = !((try? r.nodes(forXPath: ".//*[local-name()='resourcetype']/*[local-name()='calendar']")) ?? []).isEmpty
            guard isCal, let h = try? r.nodes(forXPath: "./*[local-name()='href']").first?.stringValue,
                  let url = URL(string: h.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: u3)?.absoluteURL else { continue }
            let comps = ((try? r.nodes(forXPath: ".//*[local-name()='comp']")) ?? []).compactMap { ($0 as? XMLElement)?.attribute(forName: "name")?.stringValue }
            if !comps.isEmpty && !comps.contains("VEVENT") { continue }      // reminders lists
            let name = ((try? r.nodes(forXPath: ".//*[local-name()='displayname']").first?.stringValue) ?? nil) ?? ""
            out.append((name.isEmpty ? "(unnamed)" : name, url))
        }
        return out
    }

    /// The calendar's events in the range, recurrences expanded by the server.
    func events(_ cal: URL, start: Date, stop: Date) throws -> [String] {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"; f.timeZone = TimeZone(identifier: "UTC"); f.locale = Locale(identifier: "en_US_POSIX")
        let s = f.string(from: start), e = f.string(from: stop)
        let body = """
        <?xml version="1.0"?><c:calendar-query xmlns:d="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav">
        <d:prop><c:calendar-data><c:expand start="\(s)" end="\(e)"/></c:calendar-data></d:prop>
        <c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"><c:time-range start="\(s)" end="\(e)"/></c:comp-filter></c:comp-filter></c:filter>
        </c:calendar-query>
        """
        let (d, _) = try request(cal, "REPORT", depth: "1", body)
        let doc = try XMLDocument(data: d)
        return try doc.nodes(forXPath: "//*[local-name()='calendar-data']").compactMap { $0.stringValue }
    }
}

// MARK: - ICS with the common recurrence rules

enum ICS {
    struct Prop { let name: String; let params: [String: String]; let value: String }

    static func unfold(_ text: String) -> [String] {
        var lines: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").split(separator: "\n", omittingEmptySubsequences: false) {
            if let f = raw.first, f == " " || f == "\t", !lines.isEmpty { lines[lines.count - 1] += raw.dropFirst() }
            else { lines.append(String(raw)) }
        }
        return lines
    }

    static func prop(_ line: String) -> Prop? {
        // The name and parameters end at the first ':' outside quotes.
        var inQuote = false
        var colon: String.Index?
        for i in line.indices {
            if line[i] == "\"" { inQuote.toggle() } else if line[i] == ":" && !inQuote { colon = i; break }
        }
        guard let c = colon else { return nil }
        let head = line[..<c].split(separator: ";").map(String.init)
        var params: [String: String] = [:]
        for p in head.dropFirst() {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { params[kv[0].uppercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        return Prop(name: head.first?.uppercased() ?? "", params: params, value: String(line[line.index(after: c)...]))
    }

    static func text(_ v: String) -> String {
        var out = "", esc = false
        for ch in v {
            if esc { out.append(ch == "n" || ch == "N" ? "\n" : ch); esc = false } else if ch == "\\" { esc = true } else { out.append(ch) }
        }
        return out
    }

    static let windowsZones = ["GTB Standard Time": "Europe/Istanbul", "Turkey Standard Time": "Europe/Istanbul",
                               "W. Europe Standard Time": "Europe/Berlin", "GMT Standard Time": "Europe/London",
                               "Romance Standard Time": "Europe/Paris", "Central Europe Standard Time": "Europe/Budapest",
                               "Eastern Standard Time": "America/New_York", "Pacific Standard Time": "America/Los_Angeles",
                               "Central Standard Time": "America/Chicago", "Mountain Standard Time": "America/Denver",
                               "UTC": "UTC", "Russian Standard Time": "Europe/Moscow"]

    /// A DATE or DATE-TIME: the instant, whether it is all-day, and the zone it repeats in.
    static func date(_ p: Prop) -> (Date, Bool, TimeZone)? {
        let v = p.value.trimmingCharacters(in: .whitespaces)
        var tz = TimeZone.current
        if let id = p.params["TZID"] {
            tz = TimeZone(identifier: id) ?? windowsZones[id].flatMap { TimeZone(identifier: $0) } ?? .current
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if v.count == 8 || p.params["VALUE"] == "DATE" {
            f.dateFormat = "yyyyMMdd"; f.timeZone = .current
            return f.date(from: String(v.prefix(8))).map { ($0, true, .current) }
        }
        if v.hasSuffix("Z") { tz = TimeZone(identifier: "UTC")! }
        f.dateFormat = "yyyyMMdd'T'HHmmss"; f.timeZone = tz
        return f.date(from: String(v.prefix(15))).map { ($0, false, tz) }
    }

    static func duration(_ v: String) -> TimeInterval? {
        guard let re = try? NSRegularExpression(pattern: #"^([+-])?P(?:(\d+)W)?(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$"#),
              let m = re.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) else { return nil }
        func g(_ i: Int) -> Double { Range(m.range(at: i), in: v).flatMap { Double(v[$0]) } ?? 0 }
        let s = g(2) * 604800 + g(3) * 86400 + g(4) * 3600 + g(5) * 60 + g(6)
        return Range(m.range(at: 1), in: v).map { v[$0] == "-" ? -s : s } ?? s
    }

    struct VEvent { var props: [String: Prop] = [:]; var exdates: [Prop] = [] }

    static func vevents(_ text: String) -> [VEvent] {
        var out: [VEvent] = [], cur: VEvent?, depth = 0
        for line in unfold(text) {
            let u = line.uppercased()
            if u == "BEGIN:VEVENT" { cur = VEvent(); depth = 0; continue }
            if cur != nil && u.hasPrefix("BEGIN:") { depth += 1; continue }
            if cur != nil && u.hasPrefix("END:") && depth > 0 { depth -= 1; continue }
            if u == "END:VEVENT" { if let c = cur { out.append(c) }; cur = nil; continue }
            guard cur != nil, depth == 0, let p = prop(line) else { continue }
            if p.name == "EXDATE" { cur!.exdates.append(p) } else if cur!.props[p.name] == nil { cur!.props[p.name] = p }
        }
        return out
    }

    static func events(_ text: String, start: Date, stop: Date, cal: String, color: String) -> [[String: Any]] {
        let all = vevents(text)
        // Changed occurrences (RECURRENCE-ID) replace the series' own on that start.
        var overridden = Set<String>()
        for e in all {
            if let uid = e.props["UID"]?.value, let rid = e.props["RECURRENCE-ID"], let d = date(rid) { overridden.insert("\(uid)@\(Int(d.0.timeIntervalSince1970))") }
        }
        var out: [[String: Any]] = []
        let now = Date()
        for e in all {
            guard e.props["STATUS"]?.value.uppercased() != "CANCELLED", let ds = e.props["DTSTART"], let (s0, allDay, tz) = date(ds) else { continue }
            var length: TimeInterval = allDay ? 86400 : 3600
            if let de = e.props["DTEND"], let (e0, _, _) = date(de), e0 > s0 { length = e0.timeIntervalSince(s0) }
            else if let du = e.props["DURATION"].flatMap({ duration($0.value) }), du > 0 { length = du }
            var starts = [s0]
            if let rule = e.props["RRULE"]?.value, e.props["RECURRENCE-ID"] == nil {
                let ex = Set(e.exdates.flatMap { p in p.value.split(separator: ",").compactMap {
                    date(Prop(name: p.name, params: p.params, value: String($0))).map { Int($0.0.timeIntervalSince1970) } } })
                let uid = e.props["UID"]?.value ?? ""
                starts = expand(rule, s0, tz: tz, until: stop).filter {
                    let k = Int($0.timeIntervalSince1970)
                    return !ex.contains(k) && !overridden.contains("\(uid)@\(k)")
                }
            }
            for s in starts {
                let end = s.addingTimeInterval(length)
                guard end > start, s < stop, end > now else { continue }
                out.append(["title": Engine.ascii(ICS.text(e.props["SUMMARY"]?.value ?? "(no title)"), 78),
                            "loc": Engine.ascii(ICS.text(e.props["LOCATION"]?.value ?? ""), 62), "cal": Engine.ascii(cal, 30),
                            "start": Int(s.timeIntervalSince1970), "end": Int(end.timeIntervalSince1970),
                            "all_day": allDay, "color": color])
            }
        }
        return out
    }

    static let weekdays = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]

    /// Occurrence starts of an RRULE up to `until` (DAILY, WEEKLY, MONTHLY, YEARLY with
    /// INTERVAL, COUNT, UNTIL, BYDAY and BYMONTHDAY).
    static func expand(_ rule: String, _ first: Date, tz: TimeZone, until stop: Date) -> [Date] {
        var r: [String: String] = [:]
        for part in rule.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { r[kv[0].uppercased()] = kv[1] }
        }
        var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
        let interval = max(1, Int(r["INTERVAL"] ?? "1") ?? 1)
        let count = r["COUNT"].flatMap { Int($0) }
        var end = stop
        if let u = r["UNTIL"], let d = date(Prop(name: "UNTIL", params: [:], value: u)) { end = min(end, d.0.addingTimeInterval(d.1 ? 86399 : 0)) }
        let byday: [(Int, Int)] = (r["BYDAY"] ?? "").split(separator: ",").compactMap { s in
            let s = String(s); guard s.count >= 2, let wd = weekdays[String(s.suffix(2))] else { return nil }
            return (Int(s.dropLast(2)) ?? 0, wd)
        }
        let bymonthday = (r["BYMONTHDAY"] ?? "").split(separator: ",").compactMap { Int($0) }
        let time = cal.dateComponents([.hour, .minute, .second], from: first)
        func at(_ day: Date) -> Date? {
            var c = cal.dateComponents([.year, .month, .day], from: day)
            c.hour = time.hour; c.minute = time.minute; c.second = time.second
            return cal.date(from: c)
        }
        var out: [Date] = []
        var n = 0
        func take(_ d: Date) -> Bool {      // false: stop
            if d > end { return false }
            if let count, n >= count { return false }
            if d >= first { n += 1; out.append(d) }
            return true
        }
        let freq = r["FREQ"]?.uppercased() ?? ""
        var step = 0
        loop: while step < 3000 {
            switch freq {
            case "DAILY":
                guard let d = cal.date(byAdding: .day, value: step * interval, to: first), take(d) else { break loop }
            case "WEEKLY":
                guard let wk = cal.date(byAdding: .weekOfYear, value: step * interval, to: first),
                      let weekStart = cal.dateInterval(of: .weekOfYear, for: wk)?.start else { break loop }
                let days = byday.isEmpty ? [cal.component(.weekday, from: first)] : byday.map { $0.1 }
                var inWeek: [Date] = []
                for wd in days {
                    let offset = (wd - cal.component(.weekday, from: weekStart) + 7) % 7
                    if let d = cal.date(byAdding: .day, value: offset, to: weekStart).flatMap(at) { inWeek.append(d) }
                }
                for d in inWeek.sorted() where !take(d) { break loop }
            case "MONTHLY":
                guard let m = cal.date(byAdding: .month, value: step * interval, to: cal.date(from: cal.dateComponents([.year, .month], from: first))!),
                      let range = cal.range(of: .day, in: .month, for: m) else { break loop }
                var inMonth: [Date] = []
                if !byday.isEmpty {
                    for (ord, wd) in byday {
                        let matches = range.compactMap { cal.date(byAdding: .day, value: $0 - 1, to: m) }.filter { cal.component(.weekday, from: $0) == wd }
                        let pick = ord == 0 ? matches : ord > 0 ? (ord <= matches.count ? [matches[ord - 1]] : []) : (-ord <= matches.count ? [matches[matches.count + ord]] : [])
                        inMonth += pick.compactMap(at)
                    }
                } else {
                    for md in (bymonthday.isEmpty ? [cal.component(.day, from: first)] : bymonthday) {
                        let day = md > 0 ? md : range.count + md + 1
                        if range.contains(day), let d = cal.date(byAdding: .day, value: day - 1, to: m).flatMap(at) { inMonth.append(d) }
                    }
                }
                for d in inMonth.sorted() where !take(d) { break loop }
            case "YEARLY":
                guard let d = cal.date(byAdding: .year, value: step * interval, to: first) else { break loop }
                if cal.component(.day, from: d) == cal.component(.day, from: first), !take(d) { break loop }
            default:
                _ = take(first); break loop
            }
            step += 1
        }
        return out
    }
}
