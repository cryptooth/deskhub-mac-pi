import Foundation

/// What the settings page edits (configurator/model.py): config.toml read as plain
/// JSON, checked, and written back with TOMLEdit so comments survive.
enum SettingsModel {
    static let sections = ["pages", "home", "tiles", "display", "services", "homeassistant"]
    static let agents = ["auto", "claude", "codex", "antigravity"]
    static let githubColors = ["green", "accent"]
    static let stateChoices = ["mic_mute", "speaker_mute"]

    /// key -> (table, key in it, default)
    static let services: [(String, String, String, Any)] = [
        ("hub_host", "hub", "host", "deskhub.local"),
        ("calendar_days", "calendar", "days", 7),
        ("agent", "ai", "agent", "auto"),
        ("live_limits", "claude", "live_limits", true),
        ("alerts", "claude", "alerts", true),
        ("idle_alert_seconds", "claude", "idle_alert_seconds", 30),
        ("codex_home", "codex", "home", ""),
        ("antigravity_live", "antigravity", "live_limits", true),
        ("antigravity_home", "antigravity", "home", ""),
        ("internet", "internet", "enabled", true),
        ("speedtest_hours", "internet", "speedtest_hours", 0),
        ("show_ip", "internet", "show_ip", false),
        ("steam", "steam", "enabled", true),
        ("presets", "game_presets", "enabled", true),
        ("presets_disabled", "game_presets", "disabled", [String]()),
        ("github_colors", "github", "colors", "green"),
    ]

    // MARK: meta (static part from meta.json, made once from the Python model)

    static func meta(_ cfg: [String: Any]) -> [String: Any] {
        var m: [String: Any] = [:]
        if let url = Bundle.main.url(forResource: "meta", withExtension: "json", subdirectory: "settings"),
           let d = try? Data(contentsOf: url), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { m = o }
        m["platform"] = ["computer": "Mac", "mac": true, "windows": false, "secret_store": "macOS Keychain",
                         "companion_icon": "DeskHub menu-bar icon", "hub_kind": cfg.table("hub").str("kind", "esp32").lowercased()]
        let shortcuts = shortcutNames()
        m["actions"] = (m["actions"] as? [[String: Any]] ?? []).map { a in
            var a = a
            if a["id"] as? String == "shortcut" { a["suggest"] = shortcuts }
            return a
        }
        m["presets"] = [String]()
        m["ha_icons"] = HomeAssistant.glyphs.keys.sorted()
        m["ha_grid"] = ["cols": HomeAssistant.cols, "rows": HomeAssistant.rows]
        return m
    }

    static func shortcutNames() -> [String] {
        let out = Engine.run("/usr/bin/shortcuts", ["list"], timeout: 8) ?? ""
        return Set(out.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    static func actionHelp() -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for a in meta([:])["actions"] as? [[String: Any]] ?? [] { if let id = a["id"] as? String { out[id] = a } }
        return out
    }

    static func icons() -> Set<String> {
        let raw = meta([:])["icons"]
        if let list = raw as? [String] { return Set(list) }
        if let list = raw as? [[String: Any]] { return Set(list.compactMap { $0["id"] as? String ?? $0["name"] as? String }) }
        if let d = raw as? [String: Any] { return Set(d.keys) }
        return []
    }

    // MARK: read

    static func nightText(_ cfg: [String: Any]) -> String {
        guard let (a, b) = Pages.night(cfg) else { return "" }
        return String(format: "%02d:%02d-%02d:%02d", a / 60, a % 60, b / 60, b % 60)
    }

    static func normTileState(_ v: Any) -> String {
        let s = String(describing: v).trimmingCharacters(in: .whitespaces).lowercased()
        if ["", "none", "off"].contains(s) { return "none" }
        return stateChoices.contains(s) ? s : "none"
    }

    static func rawTiles(_ cfg: [String: Any]) -> [[String: Any]] {
        cfg["shortcuts"] != nil ? cfg.tables("shortcuts") : cfg.tables("tiles")
    }

    static func screenOff(_ cfg: [String: Any]) -> Int {
        let raw = cfg.table("display")["screen_off_minutes"]
        if raw is Bool { return 0 }
        return max(0, min(cfg.table("display").int("screen_off_minutes"), 240))
    }

    static func mediaEntries(_ cfg: [String: Any]) -> [[String: Any]] {
        let media = cfg.table("media")
        return media["servers"] != nil ? media.tables("servers") : cfg.tables("media_servers")
    }

    static func read(_ cfg: [String: Any]) -> [String: Any] {
        let tiles: [[String: Any]] = rawTiles(cfg).map { t in
            var o: [String: Any] = ["label": t.str("label"), "icon": t.str("icon", "apps"), "color": t.str("color", "#2b2f3a"),
                                    "action": t.str("action"), "target": t.str("target")]
            if let st = t["state"] { o["state"] = normTileState(st) }
            return o
        }
        return [
            "hub": ["host": cfg.table("hub").str("host", "deskhub.local")],
            "pages": ["enabled": Pages.enabled(cfg), "nav": Pages.nav(cfg)],
            "home": ["header": cfg.table("home").bool("header", true), "grid": Pages.homeGrid(cfg)],
            "tiles": tiles,
            "display": ["pc_sleep": Pages.pcSleepMode(cfg), "screen_off_minutes": screenOff(cfg),
                        "night": nightText(cfg), "night_style": Pages.nightStyle(cfg)],
            "services": readServices(cfg),
            "homeassistant": readHA(cfg),
            "lists": ["calendars": cfg.table("calendar").tables("feeds").map(describeFeed),
                      "printers": cfg.tables("printers").map(describePrinter),
                      "games": cfg.tables("games").map(describeGame),
                      "media_servers": mediaEntries(cfg).map(describeMedia)],
        ]
    }

    static func readHA(_ cfg: [String: Any]) -> [String: Any] {
        ["url": HomeAssistant.baseURL(cfg),
         "grid": HomeAssistant.items(cfg).map { it -> [String: Any] in
             var o: [String: Any] = ["entity": it.entity, "x": it.x, "y": it.y, "w": it.w, "h": it.h]
             if !it.name.isEmpty { o["name"] = it.name }
             if !it.icon.isEmpty { o["icon"] = it.icon }
             if !it.color.isEmpty { o["color"] = it.color }
             return o
         }]
    }

    static func readServices(_ cfg: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (name, table, key, def) in services {
            let v = cfg.table(table)[key]
            switch def {
            case let b as Bool: out[name] = (v as? Bool) ?? b
            case is [String]: out[name] = (v as? [Any])?.map { String(describing: $0) } ?? []
            case is Int:
                if let n = v as? Int { out[name] = n } else if let d = v as? Double { out[name] = d } else { out[name] = def }
            default: out[name] = v.map { String(describing: $0) } ?? def
            }
        }
        return out
    }

    static func describeFeed(_ f: [String: Any]) -> [String: Any] {
        let caldav = f.str("type").lowercased() == "caldav"
        let url = f.str("url")
        var host = url
        if url.hasPrefix("http") || url.hasPrefix("webcal") {
            host = String(url.replacingOccurrences(of: #"^\w+://"#, with: "", options: .regularExpression).split(separator: "/").first ?? "")
        }
        let cals = f.strings("calendars")
        let where_ = caldav ? "iCloud, \(f.str("username")): \(cals.isEmpty ? "all calendars" : cals.joined(separator: ", "))"
            : (host.isEmpty ? "no address" : host)
        return ["name": f.str("name"), "color": f.str("color", "#7c9cff"), "kind": caldav ? "caldav" : "ics", "where": where_]
    }

    static func printerType(_ p: [String: Any]) -> String {
        let t = p["type"] == nil ? "bambu_lan" : p.str("type").trimmingCharacters(in: .whitespaces).lowercased()
        return ["local": "bambu_lan", "cloud": "bambu_cloud"][t] ?? t
    }

    static func describePrinter(_ p: [String: Any]) -> [String: Any] {
        let kind = printerType(p)
        let model = p.str("model").isEmpty ? (PrinterWorker.models[String(p.str("serial").prefix(3))] ?? "") : p.str("model")
        var where_: String
        if kind == "bambu_lan" || kind == "bambu_cloud" {
            let w = kind == "bambu_lan" ? "LAN \(p.str("host"))" : "cloud \(p.str("account"))"
            where_ = "\(p.str("name"))  [\(model.isEmpty ? "" : model + ", ")\(w), serial \(p.str("serial"))]"
        } else {
            where_ = "\(p.str("name"))  [\(model.isEmpty ? kind : model), \(p.str("host"))] (not in the Mac app)"
        }
        return ["name": p.str("name"), "type": kind, "where": where_]
    }

    static func describeGame(_ g: [String: Any]) -> [String: Any] {
        var how: [String] = []
        if !g.str("title").isEmpty { how.append("title \"\(g.str("title"))\"") }
        if let s = g["process"] as? String { how.append(s) } else if !g.strings("process").isEmpty { how.append(g.strings("process").joined(separator: ", ")) }
        if !g.str("match").isEmpty { how.append("command line has \"\(g.str("match"))\"") }
        var extra: [String] = []
        if !g.str("image").isEmpty { extra.append("image") }
        if !g.str("launch").isEmpty { extra.append("launch") }
        return ["name": g.str("name"), "where": how.joined(separator: "; ") + (extra.isEmpty ? "" : "  (\(extra.joined(separator: ", ")))")]
    }

    static func describeMedia(_ s: [String: Any]) -> [String: Any] {
        let kind = s.str("type").lowercased()
        let label = kind == "plex" ? "Plex" : kind == "jellyfin" ? "Jellyfin" : kind
        return ["name": s.str("name").isEmpty ? label : s.str("name"), "type": kind, "url": s.str("url")]
    }

    // MARK: checks

    static func isBool(_ v: Any?) -> Bool {
        guard let v, let n = v as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    static func num(_ v: Any?) -> Double? {
        guard let v, !isBool(v), let n = v as? NSNumber else { return nil }
        return n.doubleValue
    }

    static func problems(_ state: [String: Any]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        if let p = state["pages"] as? [String: Any] {
            var errs = (p["enabled"] as? [Any] ?? []).map { Pages.normalize($0) }.filter { !Pages.all.contains($0) }.map { "no page called '\($0)'" }
            if !["left", "right", "bottom"].contains(p["nav"] as? String ?? "") { errs.append("navigation bar must be left, right, bottom") }
            if !errs.isEmpty { out["pages"] = errs }
        }
        if let h = state["home"] as? [String: Any] {
            var items: [[String: Any]] = []
            var bad = false
            for g in h["grid"] as? [[String: Any]] ?? [] {
                guard let w = g["widget"], let x = num(g["x"]), let y = num(g["y"]), let gw = num(g["w"]), let gh = num(g["h"]) else { bad = true; break }
                items.append(["widget": Pages.widget(w), "x": Int(x), "y": Int(y), "w": Int(gw), "h": Int(gh)])
            }
            if bad { out["home"] = ["a widget is missing its place or size"] }
            else {
                var errs: [String] = [], placed: [[String: Any]] = []
                for it in items {
                    let name = it["widget"] as! String
                    guard let (ws, hs) = Pages.sizes[name] else { errs.append("\(name): no such widget"); continue }
                    let x = it["x"] as! Int, y = it["y"] as! Int, w = it["w"] as! Int, hh = it["h"] as! Int
                    if !ws.contains(w) || !hs.contains(hh) { errs.append("\(name): \(w)x\(hh) isn't a size it supports"); continue }
                    if x < 0 || y < 0 || x + w > Pages.cols || y + hh > Pages.rows { errs.append("\(name): at \(x),\(y) a \(w)x\(hh) widget runs off the 5x3 grid"); continue }
                    if let clash = placed.first(where: { g in
                        let gx = g["x"] as! Int, gy = g["y"] as! Int, gw = g["w"] as! Int, gh = g["h"] as! Int
                        return x < gx + gw && gx < x + w && y < gy + gh && gy < y + hh }) {
                        errs.append("\(name): overlaps \(clash["widget"]!)"); continue
                    }
                    placed.append(it)
                }
                if !errs.isEmpty { out["home"] = errs }
            }
        }
        if let tiles = state["tiles"] as? [[String: Any]] {
            var errs: [String] = []
            let help = actionHelp(), icons = icons()
            if tiles.count > Tiles.maxTiles { errs.append("at most \(Tiles.maxTiles) shortcuts") }
            for (i, t) in tiles.enumerated() {
                let name = (t["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "shortcut \(i + 1)"
                let action = t["action"] as? String ?? "", target = (t["target"] as? String ?? "").trimmingCharacters(in: .whitespaces)
                guard Tiles.actions.contains(action), let h = help[action] else { errs.append("\(name): pick what it does"); continue }
                let choices = h["choices"] as? [String] ?? []
                if !choices.isEmpty && !choices.contains(target) { errs.append("\(name): pick \(choices.joined(separator: ", "))") }
                else if ["keys", "run", "open", "shortcut"].contains(action) && target.isEmpty {
                    let what = (h["target"] as? String ?? "the target").split(separator: ",").first.map { $0.lowercased() } ?? "target"
                    errs.append("\(name): \(what) is empty")
                } else if action == "keys", let why = comboProblem(target) { errs.append("\(name): \(why)") }
                if !icons.isEmpty && !icons.contains(t["icon"] as? String ?? "") { errs.append("\(name): pick an icon") }
                if (t["color"] as? String ?? "").range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil { errs.append("\(name): color must look like #3a4256") }
                if let st = t["state"], !(["", "off"] + stateChoices).contains(String(describing: st).lowercased()) {
                    errs.append("\(name): state must be \(stateChoices.joined(separator: ", "))")
                }
            }
            if !errs.isEmpty { out["tiles"] = errs }
        }
        if let d = state["display"] as? [String: Any] {
            var errs: [String] = []
            if !["screen_off", "clock", "none"].contains(Pages.sleepAlias(d["pc_sleep"] as? String ?? "")) { errs.append("while the Mac sleeps: screen_off, clock, none") }
            if !["screen_off", "clock"].contains(Pages.sleepAlias(d["night_style"] as? String ?? "")) { errs.append("night style: screen_off, clock") }
            if let v = num(d["screen_off_minutes"] ?? 0), (0...240).contains(v) {} else { errs.append("screen timeout: a number from 0 to 240 minutes") }
            let night = (d["night"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if !night.isEmpty && !["off", "none"].contains(night.lowercased()) && Pages.night(["display": ["night": night]]) == nil {
                errs.append("night mode times look like 23:00-07:00")
            }
            if !errs.isEmpty { out["display"] = errs }
        }
        if let ha = state["homeassistant"] as? [String: Any] {
            var errs: [String] = []
            let url = (ha["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if !url.isEmpty && url.range(of: "^https?://[^ ]+$", options: .regularExpression) == nil {
                errs.append("the address looks like http://homeassistant.local:8123")
            }
            var placed: [HomeAssistant.Item] = []
            for g in ha["grid"] as? [[String: Any]] ?? [] {
                guard let x = num(g["x"]), let y = num(g["y"]), let w = num(g["w"]), let hh = num(g["h"]) else { errs.append("a card is missing its place or size"); break }
                let it = HomeAssistant.Item(entity: (g["entity"] as? String ?? "").lowercased(), x: Int(x), y: Int(y), w: Int(w), h: Int(hh),
                                            name: g["name"] as? String ?? "", icon: g["icon"] as? String ?? "", color: g["color"] as? String ?? "")
                if !it.entity.contains(".") { errs.append("a card has no entity"); continue }
                if !HomeAssistant.fits(placed, it) { errs.append("\(it.entity): runs off the 6x4 grid or overlaps another card"); continue }
                if !it.icon.isEmpty && HomeAssistant.glyphs[it.icon] == nil { errs.append("\(it.entity): no icon called \(it.icon)") }
                if !it.color.isEmpty && it.color.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) == nil { errs.append("\(it.entity): color must look like #3a4256") }
                placed.append(it)
            }
            if !errs.isEmpty { out["homeassistant"] = errs }
        }
        if let s = state["services"] as? [String: Any] {
            var errs: [String] = []
            let host = (s["hub_host"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if host.isEmpty || host.contains(" ") || host.contains("/") { errs.append("the board's address is a host name or IP, like deskhub.local or 192.168.1.50") }
            if !agents.contains(s["agent"] as? String ?? "") { errs.append("AI page: \(agents.joined(separator: ", "))") }
            if !githubColors.contains(s["github_colors"] as? String ?? "") { errs.append("GitHub colors: green or accent") }
            for (key, lo, hi, what) in [("calendar_days", 1.0, 60.0, "calendar days ahead"), ("idle_alert_seconds", 0, 3600, "seconds before a finished session alerts"),
                                        ("speedtest_hours", 0, 168, "hours between speed tests")] {
                let def = services.first { $0.0 == key }!.3
                guard let v = num(s[key] ?? def), v >= lo, v <= hi else { errs.append("\(what): a number from \(Int(lo)) to \(Int(hi))"); continue }
            }
            if !errs.isEmpty { out["services"] = errs }
        }
        return out
    }

    static func comboProblem(_ combo: String) -> String? {
        var key = false
        for raw in combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+") {
            let part = Keys.aliases[String(raw)] ?? String(raw)
            if Keys.modifiers[part] != nil { continue }
            if Keys.named[part] != nil || (part.count == 1 && Keys.chars[part.first!] != nil) { key = true; continue }
            return "unknown key '\(part)' in '\(combo)'"
        }
        return key || !combo.isEmpty ? nil : "no keys"
    }

    // MARK: writing

    static func normSection(_ name: String, _ v: Any) -> Any {
        if name == "pages", var p = v as? [String: Any] { p["enabled"] = (p["enabled"] as? [Any] ?? []).map { Pages.normalize($0) }; return p }
        if name == "home", var h = v as? [String: Any] {
            h["grid"] = (h["grid"] as? [[String: Any]] ?? []).map { g in
                ["widget": Pages.widget(g["widget"] ?? ""), "x": Int(num(g["x"]) ?? 0), "y": Int(num(g["y"]) ?? 0),
                 "w": Int(num(g["w"]) ?? 1), "h": Int(num(g["h"]) ?? 1)] as [String: Any]
            }
            h["header"] = h["header"] as? Bool ?? true
            return h
        }
        if name == "homeassistant", let ha = v as? [String: Any] {
            var url = (ha["url"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            while url.hasSuffix("/") { url.removeLast() }
            let grid: [[String: Any]] = (ha["grid"] as? [[String: Any]] ?? []).map { g in
                var o: [String: Any] = ["entity": (g["entity"] as? String ?? "").trimmingCharacters(in: .whitespaces).lowercased(),
                                        "x": Int(num(g["x"]) ?? 0), "y": Int(num(g["y"]) ?? 0), "w": Int(num(g["w"]) ?? 1), "h": Int(num(g["h"]) ?? 1)]
                for k in ["name", "icon", "color"] {
                    let t = (g[k] as? String ?? "").trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { o[k] = k == "color" ? t.lowercased() : t }
                }
                return o
            }
            return ["url": url, "grid": grid] as [String: Any]
        }
        if name == "display", let d = v as? [String: Any] {
            let night = (d["night"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            return ["pc_sleep": Pages.sleepAlias(d["pc_sleep"] as? String ?? "screen_off"), "screen_off_minutes": Int(num(d["screen_off_minutes"]) ?? 0),
                    "night": ["off", "none"].contains(night.lowercased()) ? "" : night,
                    "night_style": Pages.sleepAlias(d["night_style"] as? String ?? "screen_off")] as [String: Any]
        }
        return v
    }

    static func same(_ a: Any, _ b: Any) -> Bool {
        let ja = try? JSONSerialization.data(withJSONObject: ["v": a], options: .sortedKeys)
        let jb = try? JSONSerialization.data(withJSONObject: ["v": b], options: .sortedKeys)
        return ja != nil && ja == jb
    }

    /// config.toml's text with the given sections written in, and the sections that changed.
    static func apply(_ text: String, _ state: [String: Any]) throws -> (String, [String]) {
        let cfg = try TOML.parse(text)
        let before = read(cfg)
        var doc = TOMLEdit(text)
        var changed: [String] = []
        for name in sections {
            guard let v = state[name], !same(normSection(name, v), before[name]!) else { continue }
            switch name {
            case "pages": writePages(&doc, cfg, v as? [String: Any] ?? [:])
            case "home": writeHome(&doc, v as? [String: Any] ?? [:])
            case "tiles": writeTiles(&doc, cfg, v as? [[String: Any]] ?? [])
            case "display": writeDisplay(&doc, cfg, v as? [String: Any] ?? [:])
            case "services": writeServices(&doc, cfg, v as? [String: Any] ?? [:])
            case "homeassistant": writeHA(&doc, cfg, v as? [String: Any] ?? [:])
            default: break
            }
            changed.append(name)
        }
        return (doc.text, changed)
    }

    static func writePages(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ p: [String: Any]) {
        var order = ["home"]
        for raw in p["enabled"] as? [Any] ?? [] { let n = Pages.normalize(raw); if n != "home" && !order.contains(n) { order.append(n) } }
        if cfg.table("internet")["enabled"] as? Bool == false && !order.contains("internet") {
            let raw = (cfg.table("pages")["enabled"] as? [Any] ?? []).map { Pages.normalize($0) }.filter { $0 != "home" }
            if let i = raw.firstIndex(of: "internet") { order.insert("internet", at: min(i + 1, order.count)) }
        }
        if !same((cfg.table("pages")["enabled"] as? [Any]) ?? [], order) { doc.set("pages", "enabled", order) }
        let nav = p["nav"] as? String ?? "left"
        if nav != "left" || doc.has("pages", "nav") {
            if cfg.table("pages").str("nav") != nav { doc.set("pages", "nav", nav) }
        }
    }

    static func writeHome(_ doc: inout TOMLEdit, _ h: [String: Any]) {
        let header = h["header"] as? Bool ?? true
        if !doc.has("home", "header") || (try? TOML.parse(doc.text))?.table("home")["header"] as? Bool != header { doc.set("home", "header", header) }
        let grid = (normSection("home", h) as! [String: Any])["grid"] as! [[String: Any]]
        let sorted = grid.sorted { (($0["y"] as! Int), ($0["x"] as! Int)) < (($1["y"] as! Int), ($1["x"] as! Int)) }
        let rows: [Any] = sorted.map { g -> TOMLEdit.Row in [("widget", g["widget"]!), ("x", g["x"]!), ("y", g["y"]!), ("w", g["w"]!), ("h", g["h"]!)] }
        doc.set("home", "grid", rows, multiline: true)
        doc.remove("home", "left"); doc.remove("home", "right")
    }

    static func writeTiles(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ tiles: [[String: Any]]) {
        let key = cfg["shortcuts"] != nil ? "shortcuts" : cfg["tiles"] != nil ? "tiles" : "shortcuts"
        let help = actionHelp()
        let rows: [TOMLEdit.Row] = tiles.map { t in
            let action = t["action"] as? String ?? ""
            var r: TOMLEdit.Row = [("label", (t["label"] as? String ?? "").trimmingCharacters(in: .whitespaces)), ("icon", t["icon"] as? String ?? "apps"),
                                   ("color", (t["color"] as? String ?? "#2b2f3a").lowercased()), ("action", action)]
            if !(help[action]?["target"] is NSNull) && help[action]?["target"] != nil {
                r.append(("target", (t["target"] as? String ?? "").trimmingCharacters(in: .whitespaces)))
            }
            if let st = t["state"] { let s = normTileState(st); if s != "auto" { r.append(("state", s)) } }
            return r
        }
        doc.replaceBlocks(key, rows)
    }

    static func writeDisplay(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ d: [String: Any]) {
        let n = normSection("display", d) as! [String: Any]
        let disp = cfg.table("display")
        let sleep = n["pc_sleep"] as! String
        if disp.str("pc_sleep") != sleep { doc.set("display", "pc_sleep", sleep) }
        let idle = n["screen_off_minutes"] as! Int
        if (idle != 0 || disp["screen_off_minutes"] != nil) && disp["screen_off_minutes"] as? Int != idle { doc.set("display", "screen_off_minutes", idle) }
        let night = n["night"] as! String
        if !night.isEmpty, let (a, b) = Pages.night(["display": ["night": night]]) {
            let text = String(format: "%02d:%02d-%02d:%02d", a / 60, a % 60, b / 60, b % 60)
            if nightText(cfg) != text { doc.set("display", "night", text) }
        } else { doc.remove("display", "night") }
        let style = n["night_style"] as! String
        if (style != "screen_off" || disp["night_style"] != nil) && disp.str("night_style") != style { doc.set("display", "night_style", style) }
    }

    static func writeHA(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ ha: [String: Any]) {
        let n = normSection("homeassistant", ha) as! [String: Any]
        let url = n["url"] as! String
        if url != HomeAssistant.baseURL(cfg) {
            if url.isEmpty { doc.remove("homeassistant", "url") } else { doc.set("homeassistant", "url", url) }
        }
        let grid = (n["grid"] as! [[String: Any]]).sorted { (($0["y"] as! Int), ($0["x"] as! Int)) < (($1["y"] as! Int), ($1["x"] as! Int)) }
        let rows: [Any] = grid.map { g -> TOMLEdit.Row in
            var r: TOMLEdit.Row = [("entity", g["entity"]!), ("x", g["x"]!), ("y", g["y"]!), ("w", g["w"]!), ("h", g["h"]!)]
            for k in ["name", "icon", "color"] { if let v = g[k] { r.append((k, v)) } }
            return r
        }
        doc.set("homeassistant", "grid", rows, multiline: true)
        // A page with cards shows by itself; with an explicit [pages] list it has to be in it.
        if !grid.isEmpty, var list = cfg.table("pages")["enabled"] as? [Any],
           !list.contains(where: { Pages.normalize($0) == "homeassistant" }),
           (cfg.table("homeassistant")["grid"] as? [Any] ?? []).isEmpty {
            list.append("homeassistant")
            doc.set("pages", "enabled", list.map { Pages.normalize($0) })
        }
    }

    static func writeServices(_ doc: inout TOMLEdit, _ cfg: [String: Any], _ s: [String: Any]) {
        let current = readServices(cfg)
        for (name, table, key, def) in services {
            var v: Any = s[name] ?? def
            if def is Int, !(def is Bool), let d = num(v), d == d.rounded() { v = Int(d) }
            if ["hub_host", "codex_home", "antigravity_home"].contains(name) { v = String(describing: v).trimmingCharacters(in: .whitespaces) }
            if same(v, current[name]!) && (cfg.table(table)[key] != nil || same(v, def)) { continue }
            doc.set(table, key, v)
        }
    }
}
