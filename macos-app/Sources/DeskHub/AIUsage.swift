import AppKit
import Foundation

/// Step 8 of NATIVE_PLAN.md, part 1: the AI page (`ai`) and the "Claude is waiting"
/// alerts (`alert`). Ported from claude_usage.py, claude_live.py, codex_usage.py,
/// antigravity_usage.py / antigravity_live.py and claude_alerts.py. Only token counts,
/// model names and timestamps are read from the transcripts, never message text.
final class AIUsage: @unchecked Sendable {
    static let shared = AIUsage()

    private let q = DispatchQueue(label: "deskhub.ai")
    private var timer: DispatchSourceTimer?
    private var alertTimer: DispatchSourceTimer?
    private var agent = "auto"
    private var claude: ClaudeUsage?
    private var codex: TranscriptUsage?
    private var antigravity: TranscriptUsage?
    private var lastMsg: [String: Any]?
    private let alerts = ClaudeAlerts()
    private var alertsOn = true

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("ai")
            HubBridge.shared.own("claude")
            HubBridge.shared.own("alert")
            HubBridge.shared.onHub("alert_action") { m in
                let sid = String(describing: m["id"] ?? ""), action = m["action"] as? String ?? ""
                AIUsage.shared.q.async {
                    if action == "dismiss" { AIUsage.shared.alerts.dismiss(sid) }
                    else if action == "focus" { AIUsage.shared.alerts.focus(sid) }
                }
            }
            HubBridge.shared.onReady {
                AIUsage.shared.q.async {
                    if let m = AIUsage.shared.lastMsg { HubBridge.shared.send(json: m) }
                    if let a = AIUsage.shared.alerts.msg { HubBridge.shared.send(json: a) }
                }
            }
            ConfigStore.shared.onChange { new, old in
                AIUsage.shared.q.async {
                    let keys = ["ai", "codex", "antigravity"]
                    let changed = keys.contains { k in !NSDictionary(dictionary: new.table(k)).isEqual(to: old.table(k)) }
                        || new.table("claude").bool("live_limits", true) != old.table("claude").bool("live_limits", true)
                    AIUsage.shared.configure(new, rebuild: changed)
                    if changed { AIUsage.shared.tick() }
                }
            }
            self.configure(Engine.config, rebuild: true)
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now(), repeating: 5)
            t.setEventHandler { self.tick() }
            t.resume()
            self.timer = t
            let a = DispatchSource.makeTimerSource(queue: self.q)
            a.schedule(deadline: .now() + 1, repeating: 1)
            a.setEventHandler { self.alertTick() }
            a.resume()
            self.alertTimer = a
        }
    }

    private func configure(_ cfg: [String: Any], rebuild: Bool) {
        let c = cfg.table("claude")
        alertsOn = c.bool("alerts", true)
        alerts.idleAfter = c.double("idle_alert_seconds", 30)
        guard rebuild else { return }
        agent = cfg.table("ai").str("agent", "auto")
        if !["auto", "claude", "codex", "antigravity"].contains(agent) { agent = "auto" }
        claude = ["auto", "claude"].contains(agent) ? ClaudeUsage(live: c.bool("live_limits", true) ? LiveLimits() : nil) : nil
        let codexHome = Self.codexHome(cfg.table("codex").str("home"))
        codex = agent == "codex" || (agent == "auto" && FileManager.default.fileExists(atPath: codexHome.path))
            ? TranscriptUsage.codex(codexHome) : nil
        let ag = cfg.table("antigravity")
        let agBase = Self.geminiRoot(ag.str("home"))
        antigravity = agent == "antigravity" || (agent == "auto" && TranscriptUsage.antigravityInstalled(agBase))
            ? TranscriptUsage.antigravity(agBase, live: ag.bool("live_limits", true)) : nil
        Engine.log("AI page: \(agent) (claude \(claude != nil), codex \(codex != nil), antigravity \(antigravity != nil))", "ai")
    }

    private func tick() {
        let snaps: [String: [String: Any]?] = ["claude": claude?.snapshot(), "codex": codex?.snapshot(),
                                               "antigravity": antigravity?.snapshot()]
        var provider: String
        if let s = snaps[agent], s != nil {
            provider = agent
        } else {
            let available = snaps.compactMap { k, v in v.map { (k, $0) } }
            guard let best = available.max(by: { a, b in
                let la = a.1["last_active"] as? Int ?? 0, lb = b.1["last_active"] as? Int ?? 0
                return la == lb ? (b.0 == "claude") : la < lb
            }) else {
                send(["type": "ai", "provider": "claude", "limits": [String: Any](),
                      "today": ["tokens": 0, "output": 0, "messages": 0], "block": ["active": false],
                      "last_hour": 0, "days": [Int](repeating: 0, count: 7), "models": [Any](), "last_active": 0])
                return
            }
            provider = best.0
        }
        var msg = (snaps[provider] ?? nil) ?? [:]
        msg["type"] = "ai"
        msg["provider"] = provider
        send(msg)
    }

    private func send(_ m: [String: Any]) {
        lastMsg = m
        HubBridge.shared.send(json: m)
    }

    private func alertTick() {
        guard alertsOn else { return }
        if let m = alerts.poll() { HubBridge.shared.send(json: m) }
    }

    static func codexHome(_ configured: String) -> URL {
        let c = configured.trimmingCharacters(in: .whitespaces)
        if !c.isEmpty { return URL(fileURLWithPath: NSString(string: c).expandingTildeInPath) }
        if let e = ProcessInfo.processInfo.environment["CODEX_HOME"], !e.isEmpty {
            return URL(fileURLWithPath: NSString(string: e).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".codex")
    }

    static func geminiRoot(_ configured: String) -> URL {
        let c = configured.trimmingCharacters(in: .whitespaces)
        if !c.isEmpty { return URL(fileURLWithPath: NSString(string: c).expandingTildeInPath) }
        if let e = ProcessInfo.processInfo.environment["ANTIGRAVITY_HOME"], !e.trimmingCharacters(in: .whitespaces).isEmpty {
            return URL(fileURLWithPath: NSString(string: e).expandingTildeInPath)
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".gemini")
    }
}

// MARK: - shared: incremental JSONL reading and the 7-day summary

struct UsageEntry { let ts: Date; let model: String; let total: Int; let output: Int; let key: String }

/// Reads JSONL files from where the last poll stopped (complete lines only).
final class JSONLTail {
    private var offsets: [String: UInt64] = [:]

    /// New complete lines of `url` since the last call.
    func newLines(_ url: URL, size: UInt64) -> [Data] {
        var start = offsets[url.path] ?? 0
        if size < start { start = 0 }            // rewritten
        if size == start { return [] }
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        try? fh.seek(toOffset: start)
        guard let data = try? fh.readToEnd(), let nl = data.lastIndex(of: 0x0A) else { return [] }
        let done = data[data.startIndex...nl]
        offsets[url.path] = start + UInt64(done.count)
        return done.split(separator: 0x0A).map { Data($0) }
    }
}

enum UsageMath {
    static let historyDays = 7
    static let block: TimeInterval = 5 * 3600

    static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()
    static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    static func date(_ s: Any?) -> Date? {
        guard let s = s as? String else { return nil }
        if let d = iso.date(from: s) ?? isoPlain.date(from: s) { return d }
        // No time zone: UTC, as the Python side assumes.
        return isoPlain.date(from: s + "Z") ?? iso.date(from: s + "Z")
    }

    static func files(under root: URL, depthPattern: ((URL) -> Bool)? = nil) -> [URL] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let u as URL in e where u.pathExtension == "jsonl" { if depthPattern?(u) ?? true { out.append(u) } }
        return out
    }

    /// The 5-hour window: starts at the hour of the first message after the previous one ended.
    static func currentBlock(_ entries: [UsageEntry], now: Date) -> Date? {
        var start: Date?
        for e in entries where start == nil || e.ts >= start!.addingTimeInterval(block) {
            let t = e.ts.timeIntervalSince1970
            start = Date(timeIntervalSince1970: t - t.truncatingRemainder(dividingBy: 3600))
        }
        guard let s = start, now < s.addingTimeInterval(block) else { return nil }
        return s
    }

    static func summary(_ entries: [UsageEntry], type: String, limits: [String: Any], withBlock: Bool) -> [String: Any] {
        let now = Date()
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let days = (0..<historyDays).reversed().map { cal.date(byAdding: .day, value: -$0, to: today)! }
        var perDay = [Date: Int](uniqueKeysWithValues: days.map { ($0, 0) })
        var tokens = 0, output = 0, messages = 0, lastHour = 0
        var models: [String: Int] = [:]
        for e in entries {
            let d = cal.startOfDay(for: e.ts)
            if perDay[d] != nil { perDay[d]! += e.total }
            if d == today {
                tokens += e.total; output += e.output; messages += 1
                models[e.model, default: 0] += e.total
            }
            if now.timeIntervalSince(e.ts) <= 3600 { lastHour += e.total }
        }
        var block: [String: Any] = ["active": false]
        if withBlock, let start = currentBlock(entries, now: now) {
            let inBlock = entries.filter { $0.ts >= start }
            block = ["active": true, "start": Int(start.timeIntervalSince1970),
                     "reset": Int(start.addingTimeInterval(Self.block).timeIntervalSince1970),
                     "tokens": inBlock.reduce(0) { $0 + $1.total }, "messages": inBlock.count]
        }
        let top = models.filter { $0.value > 0 }.sorted { $0.value > $1.value }.prefix(4).map { ["name": $0.key, "tokens": $0.value] }
        return ["limits": limits, "type": type, "today": ["tokens": tokens, "output": output, "messages": messages],
                "block": block, "last_hour": lastHour, "days": days.map { perDay[$0] ?? 0 }, "models": Array(top),
                "last_active": Int(entries.last?.ts.timeIntervalSince1970 ?? 0)]
    }
}

// MARK: - Claude Code

final class ClaudeUsage {
    private let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects")
    private let tail = JSONLTail()
    private var seen = Set<String>()
    private var entries: [UsageEntry] = []
    let live: LiveLimits?

    init(live: LiveLimits?) { self.live = live }

    static func family(_ model: String?) -> String {
        let m = (model ?? "").lowercased()
        for f in ["fable", "opus", "sonnet", "haiku"] where m.contains(f) { return f.capitalized }
        return "Other"
    }

    private func scan() {
        let cutoff = Date().addingTimeInterval(-Double(UsageMath.historyDays + 1) * 86400)
        for url in UsageMath.files(under: root) {
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let m = v.contentModificationDate, m >= cutoff else { continue }
            for line in tail.newLines(url, size: UInt64(v.fileSize ?? 0)) { ingest(line) }
        }
    }

    private func ingest(_ line: Data) {
        guard line.range(of: Data("\"usage\"".utf8)) != nil,
              let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              d["type"] as? String == "assistant",
              let msg = d["message"] as? [String: Any], let u = msg["usage"] as? [String: Any] else { return }
        let key = "\(msg["id"] ?? "None"):\(d["requestId"] ?? "None")"
        guard seen.insert(key).inserted, let ts = UsageMath.date(d["timestamp"]) else { return }
        func n(_ k: String) -> Int { (u[k] as? NSNumber)?.intValue ?? 0 }
        let out = n("output_tokens")
        entries.append(UsageEntry(ts: ts, model: Self.family(msg["model"] as? String),
                                  total: n("input_tokens") + out + n("cache_creation_input_tokens") + n("cache_read_input_tokens"),
                                  output: out, key: key))
    }

    /// Plan limits saved by statusline_bridge.py (Claude Code's status line data).
    static func statusLineLimits() -> [String: Any] {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/claude_status.json")
        guard let data = try? Data(contentsOf: url),
              let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        let now = Date().timeIntervalSince1970
        var out: [String: Any] = [:]
        let rl = d["rate_limits"] as? [String: Any] ?? [:]
        for name in ["five_hour", "seven_day"] {
            let w = rl[name] as? [String: Any] ?? [:]
            if let pct = (w["used_percentage"] as? NSNumber)?.doubleValue, let reset = (w["resets_at"] as? NSNumber)?.doubleValue, reset > now {
                out[name] = ["pct": (pct * 10).rounded() / 10, "reset": Int(reset)]
            }
        }
        if !out.isEmpty { out["updated"] = (d["updated"] as? NSNumber)?.intValue ?? 0 }
        return out
    }

    func snapshot() -> [String: Any] {
        scan()
        let horizon = Date().addingTimeInterval(-Double(UsageMath.historyDays) * 86400)
        entries = entries.filter { $0.ts >= horizon }.sorted { $0.ts < $1.ts }
        var limits = Self.statusLineLimits()
        if let live {
            let recent = entries.last.map { Date().timeIntervalSince($0.ts) < 15 * 60 } ?? false
            let l = live.get(active: recent)
            if !l.isEmpty, (l["updated"] as? Int ?? 0) >= (limits["updated"] as? Int ?? 0) { limits = l }
            if limits.isEmpty && live.signedOut { limits = ["signin": true] }
        }
        return UsageMath.summary(entries, type: "claude", limits: limits, withBlock: true)
    }
}

/// Current plan limits from Anthropic (claude_live.py): the same lookup Claude's apps use
/// for their usage bars, with the sign-in Claude Code saved in the login keychain. No
/// messages are sent, so no tokens are used. The token stays in memory and is never
/// refreshed here; when it expires, `claude plugin list` has Claude Code renew it.
final class LiveLimits {
    private var next: TimeInterval = 0
    private var last: [String: Any] = [:]
    private var badStamp: Int?
    private var state = ""
    private var nextRenew: TimeInterval = 0
    private(set) var signedOut = false

    private func note(_ s: String, _ msg: String) {
        if s != state { state = s; if !msg.isEmpty { Engine.log("live Claude limits: \(msg)", "claude") } }
    }

    private func read() -> (token: String?, expires: TimeInterval, stamp: Int)? {
        let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/.credentials.json")
        var text: String?
        if let d = try? String(contentsOf: file, encoding: .utf8) { text = d }
        else { text = Engine.run("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"], timeout: 10)?
            .trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let text, !text.isEmpty, let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = obj["claudeAiOauth"] as? [String: Any] ?? [:]
        return (oauth["accessToken"] as? String, ((oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0) / 1000, text.hashValue)
    }

    private func renew() -> Bool {
        let now = Date().timeIntervalSince1970
        guard now >= nextRenew else { return false }
        nextRenew = now + 600
        let home = NSHomeDirectory()
        guard let claude = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.local/bin/claude",
                            home + "/.claude/local/claude"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            note("noclaude", "can't renew the sign-in, `claude` not found"); return false
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: claude)
        p.arguments = ["plugin", "list"]
        var env = ProcessInfo.processInfo.environment
        for k in env.keys where k == "CLAUDECODE" || k.hasPrefix("CLAUDE_CODE_") || k.hasPrefix("CLAUDE_AGENT_SDK_") || k.hasPrefix("ANTHROPIC_") {
            env.removeValue(forKey: k)
        }
        p.environment = env
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        let deadline = Date().addingTimeInterval(60)
        while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
        if p.isRunning { p.terminate(); return false }
        Engine.log("live Claude limits: asked Claude Code to renew its sign-in", "claude")
        return p.terminationStatus == 0
    }

    private func token(renewed: Bool = false) -> String? {
        guard let (token, expires, stamp) = read() else {
            note("nofile", "no Claude Code sign-in found; run `claude` once to sign in"); return nil
        }
        guard let token, !token.isEmpty else {
            signedOut = true
            note("notoken", "Claude Code is signed out; run `claude` and type /login"); return nil
        }
        let stale = badStamp == stamp || (expires > 0 && expires < Date().timeIntervalSince1970 + 30)
        if stale {
            if !renewed && renew() { return self.token(renewed: true) }
            if renewed { note("norenew", "the sign-in is still expired; paused until Claude Code renews it"); signedOut = true; return nil }
            note("expired", "sign-in expired; paused until Claude Code renews it (use `claude` once)")
            return nil
        }
        signedOut = false
        return token
    }

    private var fresh: Bool { !last.isEmpty && Date().timeIntervalSince1970 - Double(last["updated"] as? Int ?? 0) < 15 * 60 }

    func get(active: Bool) -> [String: Any] {
        let now = Date().timeIntervalSince1970
        if now < next { return last }
        next = now + (active ? 60 : 300)
        guard let token = token() else { return fresh ? last : [:] }
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!, timeoutInterval: 15)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("deskhub", forHTTPHeaderField: "User-Agent")
        guard let (data, status) = HTTP.sync(req) else { note("neterr", "request failed"); return fresh ? last : [:] }
        switch status {
        case 401:
            badStamp = read()?.stamp
            note("401", "sign-in was rejected; paused until Claude Code renews it"); return [:]
        case 429:
            next = now + 600; note("429", "rate limited; trying again in 10 minutes"); return fresh ? last : [:]
        case 200: break
        default: note("http\(status)", "HTTP \(status)"); return fresh ? last : [:]
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { note("badjson", "unexpected response"); return [:] }
        var out: [String: Any] = [:]
        for name in ["five_hour", "seven_day"] {
            let w = obj[name] as? [String: Any] ?? [:]
            if let pct = (w["utilization"] as? NSNumber)?.doubleValue, let reset = UsageMath.date(w["resets_at"]),
               reset.timeIntervalSince1970 > now {
                out[name] = ["pct": (pct * 10).rounded() / 10, "reset": Int(reset.timeIntervalSince1970)]
            }
        }
        if !out.isEmpty { out["updated"] = Int(now); note("ok", "receiving live limits") }
        last = out
        return out
    }
}

/// Blocking HTTP for the polling queues.
enum HTTP {
    static func sync(_ req: URLRequest) -> (Data, Int)? {
        let sem = DispatchSemaphore(value: 0)
        var result: (Data, Int)?
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let data, let http = resp as? HTTPURLResponse { result = (data, http.statusCode) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + req.timeoutInterval + 5)
        return result
    }

    static func json(_ req: URLRequest) -> (Any, Int)? {
        guard let (d, s) = sync(req) else { return nil }
        return ((try? JSONSerialization.jsonObject(with: d)) ?? [:], s)
    }
}

// MARK: - Codex and Antigravity (transcripts + their own limits)

final class TranscriptUsage {
    private let type: String
    private let files: () -> [URL]
    private let ingest: (TranscriptUsage, URL, Data) -> Void
    private let limits: (TranscriptUsage) -> [String: Any]
    private let withBlock: Bool
    private let tail = JSONLTail()
    fileprivate var entries: [String: UsageEntry] = [:]       // by key (dedupe)
    fileprivate var models: [String: String] = [:]            // codex: model per file
    fileprivate var rateLimits: [String: Any]?
    fileprivate var limitTS: TimeInterval = 0
    fileprivate var agyNext: TimeInterval = 0
    fileprivate var agyLast: [String: Any] = [:]
    fileprivate var agyRunning = false

    private init(type: String, withBlock: Bool, files: @escaping () -> [URL],
                 ingest: @escaping (TranscriptUsage, URL, Data) -> Void, limits: @escaping (TranscriptUsage) -> [String: Any]) {
        self.type = type; self.withBlock = withBlock; self.files = files; self.ingest = ingest; self.limits = limits
    }

    func snapshot() -> [String: Any] {
        let cutoff = Date().addingTimeInterval(-Double(UsageMath.historyDays + 1) * 86400)
        for url in files() {
            guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let m = v.contentModificationDate, m >= cutoff else { continue }
            for line in tail.newLines(url, size: UInt64(v.fileSize ?? 0)) { ingest(self, url, line) }
        }
        let horizon = Date().addingTimeInterval(-Double(UsageMath.historyDays) * 86400)
        entries = entries.filter { $0.value.ts >= horizon }
        let sorted = entries.values.sorted { $0.ts < $1.ts }
        return UsageMath.summary(sorted, type: type, limits: limits(self), withBlock: withBlock)
    }

    // ---- Codex ----

    static func codexModel(_ model: String) -> String {
        let parts = model.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        guard !parts.isEmpty else { return "Other" }
        var name: String, rest: [String]
        if parts[0].lowercased() == "gpt" && parts.count > 1 { name = "GPT-" + parts[1]; rest = Array(parts.dropFirst(2)) }
        else { name = parts[0].count <= 3 ? parts[0].uppercased() : parts[0].capitalized; rest = Array(parts.dropFirst()) }
        if !rest.isEmpty { name += " " + rest.map { $0.capitalized }.joined(separator: " ") }
        return String(name.prefix(15))
    }

    static func codex(_ home: URL) -> TranscriptUsage {
        TranscriptUsage(type: "codex", withBlock: false, files: {
            ["sessions", "archived_sessions"].flatMap { UsageMath.files(under: home.appendingPathComponent($0)) }
        }, ingest: { me, url, line in
            let isCtx = line.range(of: Data("\"turn_context\"".utf8)) != nil
            guard isCtx || line.range(of: Data("\"token_count\"".utf8)) != nil,
                  let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let payload = d["payload"] as? [String: Any] else { return }
            if isCtx && d["type"] as? String == "turn_context" {
                if let m = payload["model"] as? String { me.models[url.path] = m }
                return
            }
            guard d["type"] as? String == "event_msg", payload["type"] as? String == "token_count",
                  let stamp = d["timestamp"] as? String, let ts = UsageMath.date(stamp) else { return }
            if let rl = payload["rate_limits"] as? [String: Any], ts.timeIntervalSince1970 >= me.limitTS {
                me.limitTS = ts.timeIntervalSince1970; me.rateLimits = rl
            }
            guard let info = payload["info"] as? [String: Any], let last = info["last_token_usage"] as? [String: Any] else { return }
            let key = url.path + "|" + stamp
            guard me.entries[key] == nil else { return }
            let out = (last["output_tokens"] as? NSNumber)?.intValue ?? 0
            let total = (last["total_tokens"] as? NSNumber)?.intValue ?? (((last["input_tokens"] as? NSNumber)?.intValue ?? 0) + out)
            me.entries[key] = UsageEntry(ts: ts, model: codexModel(me.models[url.path] ?? ""), total: total, output: out, key: key)
        }, limits: { me in
            guard let rl = me.rateLimits else { return [:] }
            let now = Date().timeIntervalSince1970
            var out: [String: Any] = [:]
            for w in [rl["primary"], rl["secondary"]].compactMap({ $0 as? [String: Any] }) {
                guard let pct = (w["used_percent"] as? NSNumber)?.doubleValue, let reset = (w["resets_at"] as? NSNumber)?.doubleValue,
                      let mins = (w["window_minutes"] as? NSNumber)?.doubleValue, reset > now else { continue }
                let name = mins <= 360 ? "five_hour" : mins >= 1440 ? "seven_day" : nil
                if let name { out[name] = ["pct": (pct * 10).rounded() / 10, "reset": Int(reset)] }
            }
            if !out.isEmpty { out["updated"] = Int(me.limitTS) }
            return out
        })
    }

    // ---- Antigravity ----

    static let surfaces = ["antigravity", "antigravity-ide", "antigravity-cli"]

    static func antigravityInstalled(_ base: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: base.appendingPathComponent("brain").path)
            || surfaces.contains { fm.fileExists(atPath: base.appendingPathComponent($0).path) }
    }

    static func agModel(_ raw: String) -> String {
        let r = raw.trimmingCharacters(in: .whitespaces)
        guard !r.isEmpty else { return "Other" }
        let low = r.lowercased()
        for f in ["fable", "opus", "sonnet", "haiku"] where low.contains(f) { return String("Claude \(f.capitalized)".prefix(15)) }
        var parts = r.split(separator: "-").map(String.init).filter { !$0.isEmpty }
        while parts.count > 2, ["low", "medium", "high", "thinking", "preview", "latest"].contains(parts.last!.lowercased()) { parts.removeLast() }
        var name: String, rest: [String]
        if parts[0].lowercased() == "gpt" && parts.count > 1 { name = "GPT-" + parts[1]; rest = Array(parts.dropFirst(2)) }
        else if parts[0].lowercased() == "gemini" { name = "Gemini"; rest = Array(parts.dropFirst()) }
        else { name = parts[0].count <= 3 ? parts[0].uppercased() : parts[0].capitalized; rest = Array(parts.dropFirst()) }
        if !rest.isEmpty { name += " " + rest.map { $0.capitalized }.joined(separator: " ") }
        return String(name.prefix(15)).trimmingCharacters(in: .whitespaces)
    }

    static func antigravity(_ base: URL, live: Bool) -> TranscriptUsage {
        TranscriptUsage(type: "antigravity", withBlock: true, files: {
            let fm = FileManager.default
            let roots = fm.fileExists(atPath: base.appendingPathComponent("brain").path) ? [base]
                : surfaces.map { base.appendingPathComponent($0) }.filter { fm.fileExists(atPath: $0.path) }
            var out: [URL] = []
            for r in roots {
                let brain = r.appendingPathComponent("brain")
                for conv in (try? fm.contentsOfDirectory(at: brain, includingPropertiesForKeys: nil)) ?? [] {
                    let t = conv.appendingPathComponent(".system_generated/logs/transcript.jsonl")
                    if fm.fileExists(atPath: t.path) { out.append(t) }
                }
            }
            return out
        }, ingest: { me, url, line in
            guard line.range(of: Data("\"PLANNER_RESPONSE\"".utf8)) != nil,
                  let d = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  d["type"] as? String == "PLANNER_RESPONSE", d["source"] as? String == "MODEL",
                  d["status"] as? String != "RUNNING" else { return }
            let fields = ["input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens"].map { d[$0] as? NSNumber }
            guard fields.contains(where: { $0 != nil }), let ts = UsageMath.date(d["created_at"]) else { return }
            let v = fields.map { $0?.intValue ?? 0 }
            let step = d["step_index"].map { "\($0)" } ?? (d["created_at"] as? String ?? "")
            let key = url.path + "|" + step
            me.entries[key] = UsageEntry(ts: ts, model: agModel(d["model"] as? String ?? ""), total: v.reduce(0, +), output: v[1], key: key)
        }, limits: { me in
            let file = AgyQuota.readStatusFile()
            if live { AgyQuota.poll(me) }
            let best = me.agyLast
            if !file.isEmpty, (file["updated"] as? Int ?? 0) >= (best["updated"] as? Int ?? 0) { return file }
            return best
        })
    }
}

/// Antigravity's remaining quota: ~/.deskhub/antigravity_status.json, or `agy --print /usage`.
enum AgyQuota {
    static func readStatusFile() -> [String: Any] {
        let url = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/antigravity_status.json")
        guard let data = try? Data(contentsOf: url), let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return parse(d)
    }

    static func poll(_ me: TranscriptUsage) {
        let now = Date().timeIntervalSince1970
        guard now >= me.agyNext, !me.agyRunning else { return }
        me.agyNext = now + 300
        let home = NSHomeDirectory()
        guard let agy = [Engine.which("agy"), home + "/.local/bin/agy", home + "/.agy/bin/agy"].compactMap({ $0 })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        me.agyRunning = true
        DispatchQueue.global().async {
            let out = Engine.run(agy, ["--print", "/usage", "--output-format", "json"], timeout: 20) ?? ""
            let start = out.firstIndex(of: "{")
            let parsed = start.flatMap { try? JSONSerialization.jsonObject(with: Data(out[$0...].utf8)) as? [String: Any] }
            let limits = parsed.map { parse($0, updated: Date().timeIntervalSince1970) } ?? [:]
            DispatchQueue.main.async { if !limits.isEmpty { me.agyLast = limits }; me.agyRunning = false }
        }
    }

    /// Groups of buckets (remaining fractions) -> five_hour / seven_day, tightest pool first.
    static func parse(_ data: [String: Any], updated: TimeInterval? = nil) -> [String: Any] {
        let now = updated ?? ((data["updated"] as? NSNumber)?.doubleValue ?? Date().timeIntervalSince1970)
        if data["five_hour"] != nil || data["seven_day"] != nil {
            var out: [String: Any] = ["remaining": true, "updated": (data["updated"] as? NSNumber)?.intValue ?? 0]
            for k in ["five_hour", "seven_day", "pools_5h", "pools_7d"] where data[k] != nil { out[k] = data[k] }
            return out
        }
        let cmd = (data["command"] as? [String: Any])?["data"] as? [String: Any] ?? data["data"] as? [String: Any] ?? data
        var pools: [String: [String: Any]] = [:]       // "5h|Gemini"
        func add(_ hint: String, _ b: [String: Any]) {
            var pct = (b["remaining_percentage"] as? NSNumber)?.doubleValue
            if pct == nil, let f = (b["remaining_fraction"] as? NSNumber ?? b["remainingFraction"] as? NSNumber)?.doubleValue { pct = f * 100 }
            if pct == nil, let u = (b["used_percentage"] as? NSNumber)?.doubleValue { pct = 100 - u }
            guard let p = pct else { return }
            var reset = 0
            if let r = b["reset_time"] ?? b["resetTime"] ?? b["resets_at"] {
                if let n = (r as? NSNumber)?.doubleValue { reset = Int(n > 1e12 ? n / 1000 : n) }
                else if let d = UsageMath.date(r) { reset = Int(d.timeIntervalSince1970) }
            } else if let s = (b["reset_in_seconds"] as? NSNumber)?.doubleValue { reset = Int(now + s) }
            if reset != 0 && Double(reset) <= Date().timeIntervalSince1970 { return }
            let label = ["3p", "third", "claude", "gpt", "openai", "anthropic", "oss"].contains { hint.lowercased().contains($0) } ? "Claude/GPT" : "Gemini"
            let w = hint.lowercased()
            let slot = ["week", "7d", "seven_day", "7-day"].contains { w.contains($0) } ? "7d"
                : (reset != 0 && Double(reset) - now > 6 * 3600) ? "7d" : "5h"
            let entry: [String: Any] = ["name": label, "pct": (max(0, min(100, p)) * 10).rounded() / 10, "reset": reset]
            let k = slot + "|" + label
            if let old = pools[k], (old["pct"] as? Double ?? 100) <= (entry["pct"] as! Double) { return }
            pools[k] = entry
        }
        for g in cmd["groups"] as? [[String: Any]] ?? [] {
            let gh = ["id", "name", "title", "label"].map { "\(g[$0] ?? "")" }.joined(separator: " ")
            for b in g["buckets"] as? [[String: Any]] ?? [] {
                add(gh + " " + "\(b["id"] ?? b["name"] ?? "") \(b["window"] ?? b["type"] ?? "")", b)
            }
        }
        for b in cmd["buckets"] as? [[String: Any]] ?? [] { add("\(b["id"] ?? b["name"] ?? "") \(b["window"] ?? b["type"] ?? "")", b) }
        guard !pools.isEmpty else { return [:] }
        var out: [String: Any] = ["remaining": true, "updated": Int(now)]
        for (slot, key, name) in [("5h", "pools_5h", "five_hour"), ("7d", "pools_7d", "seven_day")] {
            let ps = ["Gemini", "Claude/GPT"].compactMap { pools[slot + "|" + $0] }
            if let tight = ps.min(by: { ($0["pct"] as! Double) < ($1["pct"] as! Double) }) {
                out[name] = ["pct": tight["pct"]!, "reset": tight["reset"]!]
                out[key] = ps
            }
        }
        return out
    }
}

// MARK: - "Claude is waiting for you" (claude_alerts.py)

final class ClaudeAlerts {
    var idleAfter: Double = 30
    private let root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/claude_sessions")
    private var dismissed: [String: Double] = [:]
    private var sessions: [String: [String: Any]] = [:]
    private(set) var msg: [String: Any]?
    private var msgKey = ""

    private func load() {
        let now = Date().timeIntervalSince1970
        sessions = [:]
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url), let d = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let updated = (d["updated"] as? NSNumber)?.doubleValue else { continue }
            if now - updated > 2 * 3600 { try? FileManager.default.removeItem(at: url) }
            else { sessions[url.deletingPathExtension().lastPathComponent] = d }
        }
    }

    private func updated(_ d: [String: Any]) -> Double { (d["updated"] as? NSNumber)?.doubleValue ?? 0 }

    private func pick() -> [String: Any]? {
        let now = Date().timeIntervalSince1970
        var best: (String, [String: Any])?
        for (sid, d) in sessions {
            let state = d["state"] as? String ?? "", age = now - updated(d)
            guard ["permission", "input", "idle"].contains(state), age <= 30 * 60 else { continue }
            if state == "idle" && age < idleAfter { continue }
            if dismissed[sid] == updated(d) { continue }
            if best == nil || updated(d) > updated(best!.1) { best = (sid, d) }
        }
        guard let (sid, d) = best else { return nil }
        let kind = d["state"] as? String == "permission" ? "permission" : "input"
        let message = (d["message"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let generic = kind == "permission" ? "Claude needs your permission" : "Claude is waiting for you"
        let (title, detail): (String, String) = message.hasPrefix("Claude ") ? (message, "")
            : !message.isEmpty ? (generic, message) : (generic, kind == "permission" ? "" : "Finished. Waiting for your reply")
        return ["type": "alert", "id": sid, "kind": kind, "agent": "claude", "title": Engine.ascii(title, 60),
                "detail": Engine.ascii(detail, 120), "project": Engine.ascii(d["project"] as? String, 40)]
    }

    /// A finished session counts as seen while the app that runs it is in front.
    private func markSeen() {
        guard let fg = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        for (sid, d) in sessions where d["state"] as? String == "idle" {
            if ((d["pids"] as? [NSNumber]) ?? []).contains(where: { $0.int32Value == fg }) { dismissed[sid] = updated(d) }
        }
    }

    func poll() -> [String: Any]? {
        load(); markSeen()
        let new = pick()
        let key = new.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard key != msgKey else { return nil }
        msgKey = key
        msg = new
        return new ?? ["type": "alert", "clear": true]
    }

    func dismiss(_ sid: String) { if let d = sessions[sid] { dismissed[sid] = updated(d) } }

    /// "Show on Mac": bring forward the app (terminal, Claude, VS Code…) that runs the session.
    func focus(_ sid: String) {
        if sessions[sid] == nil { load() }
        let pids = ((sessions[sid]?["pids"] as? [NSNumber]) ?? []).map { $0.int32Value }
        DispatchQueue.main.async {
            for pid in pids {
                if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                    app.activate()
                    Engine.log("alert focus \(sid): focused app of pid \(pid)", "claude")
                    return
                }
            }
            Engine.log("alert focus \(sid): no window found", "claude")
        }
    }
}
