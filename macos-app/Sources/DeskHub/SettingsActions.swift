import Foundation

/// The settings page's buttons (configurator/actions.py), the ones that make sense on a Mac.
enum SettingsActions {
    struct Failure: Error { let message: String; init(_ m: String) { message = m } }

    static let writes: Set<String> = ["calendar_add_link", "calendar_apple_add", "calendar_edit", "calendar_remove", "printer_add",
                                      "printer_remove", "media_server_remove", "game_add", "game_remove", "ha_connect"]
    /// Next to the app's own executable (DeskHub.app/Contents/MacOS/deskhub-hook).
    static var hookPath: String { Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("deskhub-hook").path }
    static let hookEvents = ["Notification", "PermissionRequest", "PreToolUse", "UserPromptSubmit", "PostToolUse", "Stop", "SessionEnd"]
    static let hookMatchers = ["PreToolUse": "AskUserQuestion|ExitPlanMode"]
    static var claudeSettings: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/settings.json") }

    static func run(_ name: String, _ args: [String: Any]) throws -> [String: Any] {
        switch name {
        case "secrets_status": return secretsStatus()
        case "ha_connect": return try haConnect(args)
        case "ha_status": return haStatus()
        case "ha_entities": return try haEntities()
        case "ha_token_remove":
            Keychain.delete(service: HomeAssistant.service, account: "token")
            HomeAssistant.shared.reconnect()
            return ["message": "Home Assistant token removed."]
        case "github_token_set": return try githubSet(args)
        case "github_token_remove":
            Keychain.delete(service: GitHubContrib.service, account: "token")
            return ["message": "GitHub token removed."]
        case "hooks_install": return try installHooks(remove: args["remove"] as? Bool ?? false)
        case "codex_check": return try codexCheck(args)
        case "antigravity_check": return try antigravityCheck(args)
        case "calendar_add_link": return try calendarAddLink(args)
        case "calendar_apple_list": return ["calendars": try appleCalendars(args).map { $0.name }]
        case "calendar_apple_add": return try calendarAppleAdd(args)
        case "calendar_edit": return try calendarEdit(args)
        case "calendar_remove": return try calendarRemove(args)
        case "printer_add": return try printerAdd(args)
        case "printer_remove": return try printerRemove(args)
        case "media_server_remove": return try mediaServerRemove(args)
        case "game_add": return try gameAdd(args)
        case "game_remove": return try gameRemove(args)
        case "open_terminal", "antigravity_agy_terminal", "antigravity_quota_check":
            throw Failure("this isn't in the Mac app yet")
        case "windows": return ["windows": [Any]()]
        case "board_read": return ["available": false, "folder": ""]
        default: throw Failure("no such action")
        }
    }

    // MARK: helpers

    static func text(_ a: [String: Any], _ k: String, _ what: String = "", required: Bool = true) throws -> String {
        let v = (a[k].map { String(describing: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if required && v.isEmpty { throw Failure("\(what.isEmpty ? k : what) is empty") }
        return v
    }

    static func color(_ a: [String: Any], _ def: String) throws -> String {
        let c = (a["color"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? def
        guard c.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil else { throw Failure("color must look like #3a4256") }
        return c.lowercased()
    }

    static func index(_ a: [String: Any], _ count: Int) throws -> Int {
        guard let i = (a["index"] as? NSNumber)?.intValue ?? Int(String(describing: a["index"] ?? "")) else { throw Failure("pick one from the list") }
        guard (0..<count).contains(i) else { throw Failure("that one is gone; reload the page") }
        return i
    }

    static func load() throws -> (TOMLEdit, [String: Any]) {
        let text = try String(contentsOf: AppSettings.configURL, encoding: .utf8)
        return (TOMLEdit(text), try TOML.parse(text))
    }

    static func save(_ doc: TOMLEdit) throws {
        _ = try TOML.parse(doc.text)        // never write a file that doesn't parse
        let tmp = AppSettings.configURL.appendingPathExtension("tmp")
        try doc.text.write(to: tmp, atomically: false, encoding: .utf8)
        _ = try FileManager.default.replaceItemAt(AppSettings.configURL, withItemAt: tmp)
    }

    /// With an explicit [pages] list, a newly configured page has to be in it to show.
    static func ensurePage(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ page: String) {
        guard var list = cfg.table("pages")["enabled"] as? [Any] else { return }
        if !list.contains(where: { Pages.normalize($0) == page }) { list.append(page); doc.set("pages", "enabled", list.map { String(describing: $0) }) }
    }

    // MARK: Home Assistant

    /// Check the address and token, keep the token in the keychain and the address in config.toml.
    /// An empty token keeps the saved one (changing only the address).
    static func haConnect(_ a: [String: Any]) throws -> [String: Any] {
        var url = try text(a, "url", "the address")
        while url.hasSuffix("/") { url.removeLast() }
        if !url.lowercased().hasPrefix("http") { url = "http://" + url }
        var token = try text(a, "token", "the token", required: false)
        if token.isEmpty {
            guard let saved = Keychain.get(service: HomeAssistant.service, account: "token") else { throw Failure("paste a long-lived access token") }
            token = saved
        }
        let place = try HomeAssistant.check(url: url, token: token)
        Keychain.set(service: HomeAssistant.service, account: "token", value: token)
        let (doc0, cfg) = try load()
        var doc = doc0
        if HomeAssistant.baseURL(cfg) != url { doc.set("homeassistant", "url", url) }
        try save(doc)
        HomeAssistant.shared.reconnect()
        return ["message": "Connected" + (place.isEmpty ? "." : " to \(place).") + " Now add entities to the page."]
    }

    static func haStatus() -> [String: Any] { HomeAssistant.shared.status }

    static func haEntities() throws -> [String: Any] {
        let url = HomeAssistant.baseURL(Engine.config)
        guard !url.isEmpty else { throw Failure("connect to Home Assistant first") }
        guard let token = Keychain.get(service: HomeAssistant.service, account: "token") else { throw Failure("paste a long-lived access token first") }
        return ["entities": try HomeAssistant.entities(url: url, token: token)]
    }

    // MARK: keys and hooks

    static func hooksState() -> String {
        guard let text = try? String(contentsOf: claudeSettings, encoding: .utf8) else { return "missing" }
        let ours = hookEvents.filter { ev in
            guard let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                  let entries = (o["hooks"] as? [String: Any])?[ev] else { return false }
            let s = String(decoding: (try? JSONSerialization.data(withJSONObject: entries)) ?? Data(), as: UTF8.self)
            return s.contains("deskhub-hook") || s.contains("hook_bridge.py")
        }
        if ours.isEmpty { return "missing" }
        return ours.count == hookEvents.count && !text.contains("hook_bridge.py") ? "current" : "old"
    }

    static func secretsStatus() -> [String: Any] {
        let cfg = Engine.config
        return ["steam_key": false, "github_token": Keychain.exists(service: GitHubContrib.service, account: "token"),
                "steam_installed": false, "hooks": hooksState(),
                "codex": codexProbe(cfg.table("codex").str("home")), "antigravity": antigravityProbe(cfg.table("antigravity").str("home"))]
    }

    static func githubSet(_ a: [String: Any]) throws -> [String: Any] {
        let token = try text(a, "token", "the token")
        var req = URLRequest(url: URL(string: "https://api.github.com/graphql")!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("deskhub", forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["query": "query { viewer { login contributionsCollection { contributionCalendar { totalContributions } } } }"])
        guard let (obj, status) = HTTP.json(req), status == 200, let o = obj as? [String: Any], o["errors"] == nil,
              let v = (o["data"] as? [String: Any])?["viewer"] as? [String: Any] else {
            throw Failure("GitHub didn't accept the token (\(HTTP.json(req)?.1 ?? 0))")
        }
        Keychain.set(service: GitHubContrib.service, account: "token", value: token)
        let total = ((v["contributionsCollection"] as? [String: Any])?["contributionCalendar"] as? [String: Any])?.int("totalContributions") ?? 0
        GitHubContrib.shared.refresh()
        return ["message": "Saved. @\(v.str("login")): \(total) contributions in the last year. Put the GitHub widget on Home or turn on the GitHub page to show it."]
    }

    /// Claude Code's hooks run DeskHub.app's deskhub-hook. Old entries (Python's
    /// hook_bridge.py) are replaced; a backup goes to ~/.deskhub/settings.json.bak.
    static func installHooks(remove: Bool) throws -> [String: Any] {
        var settings: [String: Any] = [:]
        if let d = try? Data(contentsOf: claudeSettings) {
            guard let o = try JSONSerialization.jsonObject(with: d) as? [String: Any] else { throw Failure("~/.claude/settings.json isn't a JSON object") }
            settings = o
            let bak = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/settings.json.bak")
            try? FileManager.default.removeItem(at: bak)
            try FileManager.default.copyItem(at: claudeSettings, to: bak)
        }
        // Python's hooks become deskhub-hook in place, so the rest of the file keeps its layout.
        if !remove, let raw = try? String(contentsOf: claudeSettings, encoding: .utf8), raw.contains("hook_bridge.py") {
            let new = raw.replacingOccurrences(of: #"\\"[^"]*?\\" \\"[^"]*?hook_bridge\.py\\" (\w+)"#,
                                               with: "\\\\\"\(hookPath)\\\\\" $1", options: .regularExpression)
            if let d = new.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
               let h = o["hooks"] as? [String: Any], !new.contains("hook_bridge.py"),
               hookEvents.allSatisfy({ ev in String(decoding: (try? JSONSerialization.data(withJSONObject: h[ev] ?? [])) ?? Data(), as: UTF8.self).contains("deskhub-hook") }) {
                try new.write(to: claudeSettings, atomically: true, encoding: .utf8)
                return ["message": "Hooks updated. Claude Code sessions you start from now on report to the board."]
            }
        }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        func ours(_ e: Any) -> Bool {
            let s = String(decoding: (try? JSONSerialization.data(withJSONObject: ["e": e])) ?? Data(), as: UTF8.self)
            return s.contains("hook_bridge.py") || s.contains("deskhub-hook")
        }
        for (ev, entries) in hooks {
            guard let list = entries as? [Any] else { continue }
            let kept = list.filter { !ours($0) }
            if kept.isEmpty { hooks.removeValue(forKey: ev) } else { hooks[ev] = kept }
        }
        if !remove {
            for ev in hookEvents {
                var list = hooks[ev] as? [Any] ?? []
                list.append(["matcher": hookMatchers[ev] ?? "", "hooks": [["type": "command", "command": "\"\(hookPath)\" \(ev)"]]])
                hooks[ev] = list
            }
        }
        if hooks.isEmpty { settings.removeValue(forKey: "hooks") } else { settings["hooks"] = hooks }
        try FileManager.default.createDirectory(at: claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let out = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys])
        try (String(decoding: out, as: UTF8.self) + "\n").write(to: claudeSettings, atomically: true, encoding: .utf8)
        return ["message": remove ? "Hooks removed from Claude Code." : "Hooks added. Claude Code sessions you start from now on report to the board."]
    }

    static func codexProbe(_ home: String) -> [String: Any] {
        let dir = URL(fileURLWithPath: home.isEmpty ? NSHomeDirectory() + "/.codex" : NSString(string: home).expandingTildeInPath)
        var n = 0
        if let e = FileManager.default.enumerator(at: dir.appendingPathComponent("sessions"), includingPropertiesForKeys: nil) {
            for case let u as URL in e where u.pathExtension == "jsonl" { n += 1 }
        }
        var isDir: ObjCBool = false
        return ["found": FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir) && isDir.boolValue, "sessions": n,
                "path": dir.path, "today_tokens": 0, "today_messages": 0]
    }

    static func codexCheck(_ a: [String: Any]) throws -> [String: Any] {
        let info = codexProbe(a["home"] as? String ?? "")
        guard info["found"] as? Bool == true else { throw Failure("folder not found: \(info["path"]!)") }
        let n = info["sessions"] as! Int
        return ["message": n == 0 ? "Found \(info["path"]!), waiting for your first Codex session." : "Found \(n) session\(n == 1 ? "" : "s") in \(info["path"]!).",
                "codex": info]
    }

    static func antigravityProbe(_ home: String) -> [String: Any] {
        let base = URL(fileURLWithPath: home.isEmpty ? NSHomeDirectory() + "/.gemini" : NSString(string: home).expandingTildeInPath)
        let surfaces = ["antigravity", "antigravity-cli"].filter { FileManager.default.fileExists(atPath: base.appendingPathComponent($0).path) }
        let agy = Engine.which("agy")
        return ["found": !surfaces.isEmpty, "surfaces": surfaces, "path": base.path, "transcripts": 0, "today_tokens": 0, "today_messages": 0,
                "agy_found": agy != nil, "agy_path": agy ?? "",
                "cached_quota": FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.deskhub/antigravity_status.json")]
    }

    static func antigravityCheck(_ a: [String: Any]) throws -> [String: Any] {
        let info = antigravityProbe(a["home"] as? String ?? "")
        guard info["found"] as? Bool == true else { throw Failure("no Antigravity folder found under \(info["path"]!)") }
        return ["message": "Found \((info["surfaces"] as! [String]).joined(separator: ", ")) under \(info["path"]!).", "antigravity": info]
    }

    // MARK: calendars

    static func calendarAddLink(_ a: [String: Any]) throws -> [String: Any] {
        let url = try text(a, "url", "the address")
        guard url.hasPrefix("https://") || url.hasPrefix("http://") || url.hasPrefix("webcal://") else { throw Failure("the address starts with https:// or webcal://") }
        let ics: String
        do { ics = try CalendarFeeds.load(url) } catch { throw Failure("couldn't read that address: \(CalendarFeeds.safe(error))") }
        guard ics.contains("BEGIN:VCALENDAR") else { throw Failure("couldn't read that address: it isn't a calendar") }
        let count = ICS.vevents(ics).count
        let name = try text(a, "name", required: false).isEmpty ? "Calendar" : try text(a, "name", required: false)
        var (doc, cfg) = try load()
        doc.append("calendar.feeds", [("name", name), ("url", url), ("color", try color(a, "#2dd4bf"))])
        ensurePage(&doc, cfg, "calendar")
        try save(doc)
        return ["message": "Added \(name): \(count) events found."]
    }

    static func appleCalendars(_ a: [String: Any]) throws -> [(name: String, url: URL)] {
        let user = try text(a, "username", "the Apple ID"), pw = try text(a, "password", "the password")
        do {
            let found = try CalDAV(base: CalendarFeeds.defaultCalDAV, user: user, password: pw).calendars()
            guard !found.isEmpty else { throw Failure("connected, but this account has no calendars") }
            return found
        } catch let f as Failure { throw f } catch { throw Failure("couldn't connect: \(CalendarFeeds.safe(error))") }
    }

    static func calendarAppleAdd(_ a: [String: Any]) throws -> [String: Any] {
        let found = try appleCalendars(a).map { $0.name }
        let chosen = (a["calendars"] as? [String] ?? []).filter { found.contains($0) }
        let user = try text(a, "username"), pw = try text(a, "password")
        Keychain.set(service: CalendarFeeds.caldavService, account: user, value: pw)
        var row: TOMLEdit.Row = [("type", "caldav"), ("name", try text(a, "name", required: false).isEmpty ? "iCloud" : try text(a, "name", required: false)),
                                 ("url", CalendarFeeds.defaultCalDAV), ("username", user), ("color", try color(a, "#ff5a5f"))]
        if !chosen.isEmpty && chosen.count < found.count { row.append(("calendars", chosen)) }
        var (doc, cfg) = try load()
        doc.append("calendar.feeds", row)
        ensurePage(&doc, cfg, "calendar")
        try save(doc)
        return ["message": "Added iCloud. The password is in the macOS Keychain."]
    }

    static func calendarEdit(_ a: [String: Any]) throws -> [String: Any] {
        var (doc, cfg) = try load()
        let feeds = cfg.table("calendar").tables("feeds")
        let i = try index(a, feeds.count)
        doc.setInBlock("calendar.feeds", i, "name", try text(a, "name", "the name"))
        doc.setInBlock("calendar.feeds", i, "color", try color(a, feeds[i].str("color", "#7c9cff")))
        try save(doc)
        MacCalendar.refreshSoon()
        return ["message": "Calendar changed."]
    }

    static func calendarRemove(_ a: [String: Any]) throws -> [String: Any] {
        var (doc, cfg) = try load()
        let feeds = cfg.table("calendar").tables("feeds")
        let i = try index(a, feeds.count)
        let gone = feeds[i]
        doc.removeBlock("calendar.feeds", i)
        try save(doc)
        if gone.str("type").lowercased() == "caldav", !gone.str("username").isEmpty,
           !feeds.enumerated().contains(where: { $0.offset != i && $0.element.str("username") == gone.str("username") }) {
            Keychain.delete(service: CalendarFeeds.caldavService, account: gone.str("username"))
        }
        return ["message": "Removed \(gone.str("name", "the calendar"))."]
    }

    // MARK: printers

    /// Connect to the printer's MQTT broker with the access code: ok, or why not.
    static func probeBambu(host: String, serial: String, code: String) -> (Bool, String) {
        let q = DispatchQueue(label: "deskhub.probe")
        let sem = DispatchSemaphore(value: 0)
        var result = (false, "No answer from \(host). Check the IP address, and that LAN Only Mode or Developer Mode is on.")
        let c = MQTTClient(host: host, clientID: "deskhub-probe-\(Int.random(in: 1000...9999))", user: "bblp", password: code, verifyCert: false, queue: q)
        var done = false
        c.onEvent = { ev in
            guard !done else { return }
            switch ev {
            case .connected: result = (true, "Connected."); done = true; sem.signal()
            case .refused(let rc): result = (false, [4, 5].contains(rc) ? "The printer rejected the access code." : "The printer refused the connection (\(rc))."); done = true; sem.signal()
            case .disconnected: done = true; sem.signal()
            default: break
            }
        }
        c.connect()
        _ = sem.wait(timeout: .now() + 10)
        c.close()
        return result
    }

    static func printerAdd(_ a: [String: Any]) throws -> [String: Any] {
        let kind = try text(a, "type", "the brand").lowercased()
        guard kind == "bambu_lan" || kind == "local" else { throw Failure("only Bambu Lab printers on the local network are in the Mac app") }
        let host = try text(a, "host", "the IP address")
        guard host.range(of: #"^[A-Za-z0-9.\-:\[\]]+$"#, options: .regularExpression) != nil else { throw Failure("that doesn't look like an IP address or host name") }
        let fields = a["fields"] as? [String: Any] ?? [:]
        let serial = (fields["serial"] as? String ?? "").trimmingCharacters(in: .whitespaces).uppercased()
        let code = (a["secret"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        guard !serial.isEmpty, !code.isEmpty else { throw Failure("the serial number and access code are both needed") }
        var (doc, cfg) = try load()
        let printers = cfg.tables("printers")
        if printers.count >= Printers.maxPrinters { throw Failure("the board shows at most \(Printers.maxPrinters) printers; remove one first") }
        if printers.contains(where: { $0.str("serial") == serial }) { throw Failure("\(serial) is already added") }
        let (ok, msg) = probeBambu(host: host, serial: serial, code: code)
        if !ok && !(a["force"] as? Bool ?? false) { return ["ok": false, "message": msg] }
        let name = try text(a, "name", required: false).isEmpty ? (PrinterWorker.models[String(serial.prefix(3))] ?? "Printer") : try text(a, "name", required: false)
        Keychain.set(service: Printers.bambuService, account: "lan:\(serial)", value: code)
        doc.append("printers", [("name", name), ("type", "bambu_lan"), ("serial", serial), ("host", host)])
        ensurePage(&doc, cfg, "printer")
        try save(doc)
        return ["ok": true, "message": "Added \(name)."]
    }

    static func printerRemove(_ a: [String: Any]) throws -> [String: Any] {
        var (doc, cfg) = try load()
        let printers = cfg.tables("printers")
        let i = try index(a, printers.count)
        let gone = printers[i]
        doc.removeBlock("printers", i)
        try save(doc)
        let kind = SettingsModel.printerType(gone)
        if kind == "bambu_lan" { Keychain.delete(service: Printers.bambuService, account: "lan:\(gone.str("serial"))") }
        else if kind == "bambu_cloud", !printers.enumerated().contains(where: { $0.offset != i && $0.element.str("account") == gone.str("account") }) {
            Keychain.delete(service: Printers.bambuService, account: gone.str("account"))
        }
        return ["message": "Removed \(gone.str("name", "the printer"))."]
    }

    static func mediaServerRemove(_ a: [String: Any]) throws -> [String: Any] {
        var (doc, cfg) = try load()
        let inMedia = cfg.table("media")["servers"] != nil
        let entries = SettingsModel.mediaEntries(cfg)
        let i = try index(a, entries.count)
        doc.removeBlock(inMedia ? "media.servers" : "media_servers", i)
        try save(doc)
        Keychain.delete(service: "deskhub-media", account: entries[i].str("url").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        return ["message": "Removed \(entries[i].str("name", entries[i].str("url")))."]
    }

    // MARK: games

    static func gameAdd(_ a: [String: Any]) throws -> [String: Any] {
        let name = try text(a, "name", "the name")
        var procs: [String] = (a["process"] as? [String]) ?? []
        if let s = a["process"] as? String { procs = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        let title = try text(a, "title", required: false)
        guard !procs.isEmpty || !title.isEmpty else { throw Failure("a program name or a window title is needed") }
        var (doc, cfg) = try load()
        if cfg.tables("games").contains(where: { $0.str("name").lowercased() == name.lowercased() }) { throw Failure("\"\(name)\" is already added") }
        var row: TOMLEdit.Row = [("name", name)]
        if !title.isEmpty { row.append(("title", title)) }
        if !procs.isEmpty { row.append(("process", procs.count == 1 ? procs[0] as Any : procs as Any)) }
        let match = try text(a, "match", required: false)
        if !match.isEmpty && title.isEmpty { row.append(("match", match)) }
        for k in ["image", "launch"] {
            let v = try text(a, k, required: false).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !v.isEmpty { row.append((k, v)) }
        }
        doc.append("games", row)
        ensurePage(&doc, cfg, "games")
        try save(doc)
        return ["message": "Added \(name)."]
    }

    static func gameRemove(_ a: [String: Any]) throws -> [String: Any] {
        var (doc, cfg) = try load()
        let games = cfg.tables("games")
        let i = try index(a, games.count)
        doc.removeBlock("games", i)
        try save(doc)
        return ["message": "Removed \(games[i].str("name", "the game"))."]
    }
}
