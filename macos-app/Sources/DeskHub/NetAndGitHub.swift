import Darwin
import Foundation
import Network

/// Step 8, part 3: the Internet view (`net`, the speed test) and the GitHub
/// contributions (`github`). Ported from netstats.py and github.py.
final class NetStats: @unchecked Sendable {
    static let shared = NetStats()
    private let q = DispatchQueue(label: "deskhub.net")
    private var timer: DispatchSourceTimer?
    private var speedTimer: DispatchSourceTimer?
    private var samples: [Double?] = []
    private var online = false
    private var upSince: TimeInterval?
    private var lastDrop: [String: Int]?
    private var wentOffline: TimeInterval?
    private var testing = false
    private var speed: [String: Any]?
    private var ip = ""
    private var ipAt: TimeInterval = 0
    private var lastTotal: UInt64?
    private var day = "", month = ""
    private var todayBytes = 0, monthBytes = 0
    private var savedAt: TimeInterval = 0
    private var speedtestAt: TimeInterval = -120
    private var enabled = false
    private var hours = 0.0
    private let stateFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/net_usage.json")
    private static let cf = "https://speed.cloudflare.com"

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("net")
            HubBridge.shared.onHub("speedtest") { _ in NetStats.shared.q.async { NetStats.shared.speedtest() } }
            ConfigStore.shared.onChange { new, _ in NetStats.shared.q.async { NetStats.shared.configure(new) } }
            self.load()
            self.configure(Engine.config)
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now(), repeating: 2)
            t.setEventHandler { self.tick() }
            t.resume()
            self.timer = t
        }
    }

    private func configure(_ cfg: [String: Any]) {
        let ic = cfg.table("internet")
        let shown = Pages.enabled(cfg).contains("internet") || Pages.homeGrid(cfg).contains { $0["widget"] as? String == "internet" }
        enabled = ic.bool("enabled", true) && shown
        let h = ic.double("speedtest_hours", 0)
        if h != hours {
            hours = h
            speedTimer?.cancel(); speedTimer = nil
            if h > 0 {
                let t = DispatchSource.makeTimerSource(queue: q)
                t.schedule(deadline: .now() + h * 3600, repeating: h * 3600)
                t.setEventHandler { [weak self] in self?.speedtest() }
                t.resume()
                speedTimer = t
            }
        }
    }

    private var showIP: Bool { Engine.config.table("internet").bool("show_ip", false) }

    private func load() {
        guard let d = try? Data(contentsOf: stateFile), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        speed = o["speed"] as? [String: Any]
        day = o.str("day"); month = o.str("month")
        todayBytes = o.int("today"); monthBytes = o.int("month_bytes")
    }

    private func save() {
        savedAt = Date().timeIntervalSince1970
        let d: [String: Any] = ["day": day, "month": month, "today": todayBytes, "month_bytes": monthBytes, "speed": speed ?? NSNull()]
        if let data = try? JSONSerialization.data(withJSONObject: d) { try? data.write(to: stateFile, options: .atomic) }
    }

    /// TCP connect time in ms to 1.1.1.1 or 8.8.8.8 (port 443).
    private func probe() -> Double? {
        for host in ["1.1.1.1", "8.8.8.8"] {
            let start = Date()
            let sem = DispatchSemaphore(value: 0)
            var ok = false
            let c = NWConnection(host: NWEndpoint.Host(host), port: 443, using: .tcp)
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: ok = true; sem.signal()
                case .failed, .waiting: sem.signal()
                default: break
                }
            }
            c.start(queue: DispatchQueue.global())
            _ = sem.wait(timeout: .now() + 1)
            c.cancel()
            if ok { return Date().timeIntervalSince(start) * 1000 }
        }
        return nil
    }

    private func tick() {
        guard enabled else { return }
        let now = Date().timeIntervalSince1970
        let ms = probe()
        samples.append(ms)
        if samples.count > 60 { samples.removeFirst(samples.count - 60) }
        let isOnline = samples.suffix(3).contains { $0 != nil }
        if isOnline && !online {
            if let w = wentOffline { lastDrop = ["at": Int(w), "dur_s": Int(now - w)]; wentOffline = nil }
            upSince = now
        } else if !isOnline && online {
            wentOffline = now
        }
        online = isOnline
        usage(now)
        if showIP && now - ipAt >= 1800 { ipAt = now; refreshIP() }
        HubBridge.shared.send(json: message())
    }

    private func usage(_ now: TimeInterval) {
        var total: UInt64 = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let a = ifa.ifa_addr, a.pointee.sa_family == UInt8(AF_LINK), ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let data = ifa.ifa_data else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            total += UInt64(d.ifi_ibytes) + UInt64(d.ifi_obytes)
        }
        freeifaddrs(ifap)
        let delta = lastTotal.map { total >= $0 ? Int(total - $0) : 0 } ?? 0
        lastTotal = total
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let d = f.string(from: Date(timeIntervalSince1970: now)), m = String(d.prefix(7))
        var changed = false
        if d != day { day = d; todayBytes = 0; changed = true }
        if m != month { month = m; monthBytes = 0; changed = true }
        todayBytes += delta; monthBytes += delta
        if changed || now - savedAt >= 60 { save() }
    }

    private func refreshIP() {
        var req = URLRequest(url: URL(string: Self.cf + "/cdn-cgi/trace")!, timeoutInterval: 10)
        req.setValue("deskhub", forHTTPHeaderField: "User-Agent")
        guard let (d, _) = HTTP.sync(req) else { return }
        for line in String(decoding: d, as: UTF8.self).split(separator: "\n") where line.hasPrefix("ip=") {
            ip = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
    }

    private func speedtest() {
        let now = Date().timeIntervalSince1970
        guard enabled, !testing, now - speedtestAt >= 120 else { return }
        speedtestAt = now
        testing = true
        HubBridge.shared.send(json: message())
        DispatchQueue.global().async {
            let result = Self.runSpeedtest()
            self.q.async {
                if let result { self.speed = result; self.save() } else { Engine.log("speed test failed", level: "WARNING", "net") }
                self.testing = false
                HubBridge.shared.send(json: self.message())
            }
        }
    }

    private static func runSpeedtest() -> [String: Any]? {
        let s = URLSession(configuration: .ephemeral)
        func timed(_ req: URLRequest) -> (Double, Int)? {
            let start = Date(); let sem = DispatchSemaphore(value: 0); var n: Int?
            s.dataTask(with: req) { d, r, _ in if (r as? HTTPURLResponse)?.statusCode == 200 { n = d?.count ?? 0 }; sem.signal() }.resume()
            _ = sem.wait(timeout: .now() + 60)
            return n.map { (max(Date().timeIntervalSince(start), 1e-6), $0) }
        }
        var pings: [Double] = []
        for _ in 0..<5 {
            guard let (t, _) = timed(URLRequest(url: URL(string: cf + "/__down?bytes=0")!)) else { return nil }
            pings.append(t * 1000)
        }
        guard let (downS, n) = timed(URLRequest(url: URL(string: cf + "/__down?bytes=25000000")!)) else { return nil }
        var up = URLRequest(url: URL(string: cf + "/__up")!)
        up.httpMethod = "POST"; up.httpBody = Data(count: 10_000_000)
        guard let (upS, _) = timed(up) else { return nil }
        let r1 = { (v: Double) in (v * 10).rounded() / 10 }
        return ["down_mbps": r1(Double(n) * 8 / downS / 1e6), "up_mbps": r1(10_000_000 * 8 / upS / 1e6),
                "ping_ms": r1(pings.sorted()[2]), "at": Int(Date().timeIntervalSince1970)]
    }

    private func message() -> [String: Any] {
        let ok = samples.compactMap { $0 }
        let recent = Array(ok.suffix(5)).sorted()
        func r1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
        var latency: Any = NSNull()
        if !recent.isEmpty {
            let mid = recent.count / 2
            let median: Double = recent.count % 2 == 1 ? recent[mid] : (recent[mid - 1] + recent[mid]) / 2
            latency = r1(median)
        }
        var jitter: Any = NSNull()
        if ok.count >= 2 {
            var sum = 0.0
            for i in 1..<ok.count { sum += abs(ok[i] - ok[i - 1]) }
            jitter = r1(sum / Double(ok.count - 1))
        }
        let missing = Double(samples.filter { $0 == nil }.count)
        let loss = samples.isEmpty ? 0 : Int((100 * missing / Double(samples.count)).rounded())
        return ["type": "net", "online": online, "latency_ms": latency, "jitter_ms": jitter, "loss_pct": loss,
                "hist": samples.map { $0.map { Int($0.rounded()) } ?? -1 }, "up_since": upSince.map { Int($0) } as Any? ?? NSNull(),
                "last_drop": lastDrop as Any? ?? NSNull(), "today_bytes": todayBytes, "month_bytes": monthBytes,
                "speed": speed as Any? ?? NSNull(), "testing": testing, "ip": showIP ? ip : ""]
    }
}

// MARK: - GitHub contributions

final class GitHubContrib: @unchecked Sendable {
    static let shared = GitHubContrib()
    private let q = DispatchQueue(label: "deskhub.github")
    private var timer: DispatchSourceTimer?
    private var next: TimeInterval = 0
    private var msg: [String: Any]?
    private var msgKey = ""

    static let service = "deskhub-github"
    static let levels = ["NONE": 0, "FIRST_QUARTILE": 1, "SECOND_QUARTILE": 2, "THIRD_QUARTILE": 3, "FOURTH_QUARTILE": 4]
    static let months = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(separator: " ").map(String.init)
    static let query = """
    query { viewer { id login contributionsCollection {
      totalCommitContributions totalPullRequestContributions totalPullRequestReviewContributions
      totalIssueContributions restrictedContributionsCount
      commitContributionsByRepository(maxRepositories: 5) { repository { name } contributions { totalCount } }
      contributionCalendar {
      totalContributions weeks { contributionDays { date weekday contributionCount contributionLevel } } } } } }
    """
    static let privateQuery = """
    query($id: ID!, $since: GitTimestamp!) { viewer { repositories(first: 50, privacy: PRIVATE,
      ownerAffiliations: [OWNER, COLLABORATOR, ORGANIZATION_MEMBER], orderBy: {field: PUSHED_AT, direction: DESC}) {
      nodes { name pushedAt defaultBranchRef { target { ... on Commit {
        history(since: $since, author: {id: $id}) { totalCount } } } } } } } }
    """

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("github")
            HubBridge.shared.onReady { GitHubContrib.shared.q.async { if let m = GitHubContrib.shared.msg { HubBridge.shared.send(json: m) } } }
            ConfigStore.shared.onChange { _, _ in GitHubContrib.shared.q.async { GitHubContrib.shared.next = 0 } }
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 3, repeating: 30)
            t.setEventHandler { self.poll() }
            t.resume()
            self.timer = t
        }
    }

    /// Ask GitHub again now (a new token was saved).
    func refresh() { q.async { self.next = 0; self.msgKey = ""; self.poll() } }

    private func wanted(_ cfg: [String: Any]) -> Bool {
        cfg.table("github").bool("enabled", true)
            && (Pages.homeGrid(cfg).contains { $0["widget"] as? String == "github" } || Pages.enabled(cfg).contains("github"))
    }

    private func post(_ token: String, _ query: String, _ vars: [String: Any] = [:]) -> [String: Any]? {
        var req = URLRequest(url: URL(string: "https://api.github.com/graphql")!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("deskhub", forHTTPHeaderField: "User-Agent")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": vars])
        guard let (obj, status) = HTTP.json(req), status == 200, let o = obj as? [String: Any], o["errors"] == nil else { return nil }
        return o["data"] as? [String: Any]
    }

    private func poll() {
        let cfg = Engine.config
        let now = Date().timeIntervalSince1970
        guard wanted(cfg), now >= next else { return }
        guard let token = Keychain.get(service: Self.service, account: "token"), !token.isEmpty else { next = now + 600; return }
        guard let data = post(token, Self.query), let v = data["viewer"] as? [String: Any],
              let cc = v["contributionsCollection"] as? [String: Any], let cal = cc["contributionCalendar"] as? [String: Any] else {
            Engine.log("GitHub contributions failed; trying again in 10 minutes", level: "WARNING", "github")
            next = now + 600
            return
        }
        next = now + 900
        let days = (cal["weeks"] as? [[String: Any]] ?? []).flatMap { $0["contributionDays"] as? [[String: Any]] ?? [] }
        let kinds: [String: Int] = ["commits": cc.int("totalCommitContributions"), "prs": cc.int("totalPullRequestContributions"),
                                    "reviews": cc.int("totalPullRequestReviewContributions"), "issues": cc.int("totalIssueContributions"),
                                    "private": cc.int("restrictedContributionsCount")]
        var repos: [[String: Any]] = (cc["commitContributionsByRepository"] as? [[String: Any]] ?? []).map {
            ["name": Engine.ascii(($0["repository"] as? [String: Any])?.str("name"), 32), "count": ($0["contributions"] as? [String: Any])?.int("totalCount") ?? 0]
        }
        if kinds["private"]! > 0, let id = v["id"] as? String {
            let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-365 * 86400))
            if let p = post(token, Self.privateQuery, ["id": id, "since": since]),
               let nodes = ((p["viewer"] as? [String: Any])?["repositories"] as? [String: Any])?["nodes"] as? [[String: Any]] {
                for n in nodes {
                    let c = (((n["defaultBranchRef"] as? [String: Any])?["target"] as? [String: Any])?["history"] as? [String: Any])?.int("totalCount") ?? 0
                    if c > 0 { repos.append(["name": Engine.ascii(n.str("name"), 32), "count": c]) }
                }
            }
        }
        repos.sort { ($0["count"] as! Int) > ($1["count"] as! Int) }
        let m = Self.message(login: v.str("login"), total: cal.int("totalContributions"), days: days, kinds: kinds,
                             repos: Array(repos.prefix(4)), accent: cfg.table("github").str("colors", "green").lowercased() == "accent")
        let key = (try? JSONSerialization.data(withJSONObject: m, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard key != msgKey else { return }
        msgKey = key; msg = m
        Engine.log("GitHub: \(m["total"] ?? 0) contributions in the last year, \(m["today"] ?? 0) today", "github")
        HubBridge.shared.send(json: m)
    }

    static func message(login: String, total: Int, days: [[String: Any]], kinds: [String: Int], repos: [[String: Any]], accent: Bool) -> [String: Any] {
        let counts = days.map { $0.int("contributionCount") }
        let lv = days.map { String(levels[$0.str("contributionLevel")] ?? 0) }.joined()
        let startW = days.first?.int("weekday") ?? 0
        var monthLabels: [[Any]] = []
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"; df.timeZone = TimeZone(identifier: "UTC")
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        for (i, d) in days.enumerated() {
            guard let date = df.date(from: d.str("date")) else { continue }
            let c = cal.dateComponents([.day, .month], from: date)
            if c.day! <= 7 && (i + startW) % 7 == 0 { monthLabels.append([(i + startW) / 7, months[c.month! - 1]]) }
        }
        let n = counts.count
        let todayW = n > 0 ? (n - 1 + startW) % 7 : 0
        let weekDays = n > 0 ? Array(counts[(n - 1 - todayW)...]) : []
        let lwStart = max(0, n - 8 - todayW), lwEnd = max(lwStart, n - 1 - todayW)
        let lastWeekDays = n > 0 ? Array(counts[lwStart..<lwEnd]) : []
        var streak = 0
        var end = n > 0 && counts[n - 1] > 0 ? n - 1 : n - 2
        while end >= 0 && counts[end] > 0 { streak += 1; end -= 1 }
        var longest = 0, run = 0
        for c in counts { run = c > 0 ? run + 1 : 0; longest = max(longest, run) }
        let best = counts.indices.max { counts[$0] < counts[$1] }       // first maximum, as Python's max()
        let bestIdx = best.flatMap { b in counts.firstIndex(of: counts[b]) }
        var bestDate = ""
        if let b = bestIdx, counts[b] > 0, let d = df.date(from: days[b].str("date")) {
            let c = cal.dateComponents([.day, .month], from: d)
            bestDate = "\(months[c.month! - 1]) \(c.day!)"
        }
        return ["type": "github", "login": login, "total": total, "levels": lv, "start_wday": startW, "months": monthLabels,
                "today": counts.last ?? 0, "week": weekDays.reduce(0, +), "last_week": lastWeekDays.reduce(0, +),
                "streak": streak, "longest": longest, "best": bestIdx.map { counts[$0] } ?? 0, "best_date": bestDate,
                "week_days": weekDays, "last_week_days": lastWeekDays, "kinds": kinds, "repos": repos, "accent": accent]
    }
}
