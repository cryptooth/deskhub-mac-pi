import AppKit
import Carbon.HIToolbox
import Foundation

/// Steps 5–7 of NATIVE_PLAN.md: what the board shows and does from config.toml —
/// which pages and where the bar goes (`layout`), the Home grid (`home`), the
/// shortcut tiles (`tiles`, `tile_state`, taps) and the Mac's display sleep (`pc_power`).
final class Board: @unchecked Sendable {
    static let shared = Board()

    private let q = DispatchQueue(label: "deskhub.board")
    private var tiles: [[String: Any]] = []
    private var sent: [String: String] = [:]          // last JSON sent per type
    private var asleep = false
    private var micRestore = 75
    private var stateTimer: DispatchSourceTimer?

    func start() {
        q.async {
            for t in ["layout", "home", "tiles", "tile_state", "pc_power"] { HubBridge.shared.own(t) }
            HubBridge.shared.onHub("shortcut") { m in
                let i = (m["id"] as? NSNumber)?.intValue ?? -1
                Board.shared.q.async { Board.shared.tap(i) }
            }
            // Everything the hub keeps in RAM goes again after each (re)connect.
            HubBridge.shared.onReady { Board.shared.q.async { Board.shared.sent = [:]; Board.shared.sendAll() } }
            ConfigStore.shared.onChange { _, _ in Board.shared.q.async { Board.shared.sendAll() } }
            self.watchDisplay()
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { self.sendTileStates() }
            t.resume()
            self.stateTimer = t
            self.sendAll()
        }
    }

    private func sendOnce(_ msg: [String: Any]) {
        guard let type = msg["type"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys]) else { return }
        let s = String(decoding: data, as: UTF8.self)
        if sent[type] == s { return }
        sent[type] = s
        HubBridge.shared.send(json: msg)
    }

    private func sendAll() {
        let cfg = Engine.config
        tiles = Tiles.load(cfg)
        sendOnce(Pages.layoutMessage(cfg))
        sendOnce(["type": "pc_power", "asleep": asleep])
        sendOnce(Pages.homeMessage(cfg))
        sendOnce(["type": "tiles", "tiles": tiles.map { ["label": $0["label"]!, "icon": $0["icon"]!, "color": $0["color"]!] }])
        sendTileStates()
    }

    // MARK: display sleep

    private func watchDisplay() {
        let nc = NSWorkspace.shared.notificationCenter
        let set = { (v: Bool) in Board.shared.q.async { Board.shared.setAsleep(v) } }
        nc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: nil) { _ in set(true) }
        nc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil) { _ in set(false) }
        // Before a system sleep the network goes soon: tell the board first.
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { _ in
            Board.shared.q.sync { Board.shared.setAsleep(true) }
            Thread.sleep(forTimeInterval: 0.5)
        }
        nc.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: nil) { _ in set(false) }
        asleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
    }

    private func setAsleep(_ v: Bool) {
        guard v != asleep else { return }
        asleep = v
        // "none": the board ignores it anyway, but say nothing at all, as Python did.
        if Pages.pcSleepMode(Engine.config) != "none" {
            Engine.log("display \(v ? "asleep" : "awake")", "power")
        }
        sendOnce(["type": "pc_power", "asleep": v])
    }

    // MARK: tiles

    private func sendTileStates() {
        let wanted = Set(tiles.compactMap { $0["state"] as? String }.filter { !$0.isEmpty })
        guard !wanted.isEmpty else { sendOnce(["type": "tile_state", "on": [Int]()]); return }
        var states: [String: Bool] = [:]
        if wanted.contains("speaker_mute") { states["speaker_mute"] = Self.osa("output muted of (get volume settings)") == "true" }
        if wanted.contains("mic_mute"), let v = Int(Self.osa("input volume of (get volume settings)")) { states["mic_mute"] = v == 0 }
        let on = tiles.indices.filter { i in (tiles[i]["state"] as? String).map { states[$0] == true } ?? false }
        sendOnce(["type": "tile_state", "on": on])
    }

    private func tap(_ i: Int) {
        guard tiles.indices.contains(i) else { return }
        let t = tiles[i]
        let action = t["action"] as? String ?? "", target = t["target"] as? String ?? ""
        Engine.log("shortcut \"\(t["label"] ?? "")\": \(action) \(target)", "shortcuts")
        switch action {
        case "keys":
            do { try Keys.press(target) } catch { Engine.log("\(error)", level: "WARNING", "shortcuts") }
        case "run":
            Engine.spawn("/bin/zsh", ["-lc", target])
        case "open":
            Self.open(target)
        case "volume":
            if target == "mute" {
                Self.osa("set volume output muted not (output muted of (get volume settings))")
            } else {
                Self.osa("set volume output volume ((output volume of (get volume settings)) + \(target == "up" ? 6 : -6))")
            }
        case "mic":
            // macOS has no mic mute switch: input volume 0, then back to what it was.
            if let v = Int(Self.osa("input volume of (get volume settings)")) {
                if v > 0 { micRestore = v; Self.osa("set volume input volume 0") }
                else { Self.osa("set volume input volume \(micRestore)") }
            }
        case "lock":
            // Control-Command-Q, as in the Apple menu; else sleep the display (locks if a password is set).
            if Engine.run("/usr/bin/osascript", ["-e", "tell application \"System Events\" to keystroke \"q\" using {control down, command down}"]) == nil {
                Engine.run("/usr/bin/pmset", ["displaysleepnow"])
            }
        case "media":
            MacMedia.shared.command(target, 0)
        case "shortcut":
            Engine.spawn("/usr/bin/shortcuts", ["run", target])
        default:
            Engine.log("tile \(i): unknown action \(action)", level: "WARNING", "shortcuts")
        }
        sendTileStates()
    }

    /// A file, folder, app (name or .app path) or URL.
    static func open(_ target: String) {
        let path = (NSString(string: target).expandingTildeInPath as String)
        if FileManager.default.fileExists(atPath: path) || path.range(of: "^[a-z][a-z0-9+.-]*://", options: .regularExpression) != nil {
            Engine.spawn("/usr/bin/open", [path])
        } else {
            Engine.spawn("/usr/bin/open", ["-a", path])
        }
    }

    @discardableResult
    static func osa(_ script: String) -> String {
        (Engine.run("/usr/bin/osascript", ["-e", script], timeout: 4) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - pages and Home (deskhub/pages.py)

enum Pages {
    static let all = ["home", "stats", "ai", "calendar", "weather", "media", "printer", "shortcuts", "timer", "games",
                      "internet", "github", "homeassistant", "display"]
    static let aliases = ["network": "internet", "net": "internet", "claude": "ai", "ha": "homeassistant", "home_assistant": "homeassistant"]
    /// Shortcuts and then Display (brightness) close the bar, as on the hub.
    static let defaultOrder = all.filter { $0 != "shortcuts" && $0 != "display" } + ["shortcuts", "display"]

    static func normalize(_ n: Any) -> String {
        let s = String(describing: n).trimmingCharacters(in: .whitespaces).lowercased()
        return aliases[s] ?? s
    }

    static func enabled(_ cfg: [String: Any]) -> [String] {
        let netOff = cfg.table("internet")["enabled"] as? Bool == false
        guard let list = cfg.table("pages")["enabled"] as? [Any] else {
            var want = Set(all.filter { !["printer", "games", "github", "homeassistant"].contains($0) })
            if netOff { want.remove("internet") }
            if !cfg.tables("printers").isEmpty { want.insert("printer") }
            if !cfg.tables("games").isEmpty { want.insert("games") }
            if homeGrid(cfg).contains(where: { $0["widget"] as? String == "github" }) { want.insert("github") }
            if !HomeAssistant.baseURL(cfg).isEmpty && !HomeAssistant.items(cfg).isEmpty { want.insert("homeassistant") }
            return defaultOrder.filter { $0 == "home" || want.contains($0) }
        }
        var order = ["home"]
        for raw in list {
            let n = normalize(raw)
            if n == "internet" && netOff { continue }
            if all.contains(n) && !order.contains(n) { order.append(n) }
        }
        if !order.contains("display") { order.append("display") }   // always shown, like Home
        return order
    }

    static func nav(_ cfg: [String: Any]) -> String {
        let n = cfg.table("pages").str("nav", "left").lowercased()
        return ["left", "right", "bottom"].contains(n) ? n : "left"
    }

    static func sleepAlias(_ v: String) -> String {
        let s = v.trimmingCharacters(in: .whitespaces).lowercased()
        return ["off": "screen_off", "dark": "screen_off"][s] ?? s
    }

    static func pcSleepMode(_ cfg: [String: Any]) -> String {
        let m = sleepAlias(cfg.table("display").str("pc_sleep", "screen_off"))
        return ["screen_off", "clock", "none"].contains(m) ? m : "screen_off"
    }

    static func nightStyle(_ cfg: [String: Any]) -> String {
        let m = sleepAlias(cfg.table("display").str("night_style", "screen_off"))
        return ["screen_off", "clock"].contains(m) ? m : "screen_off"
    }

    /// "23:00", "7:30", "7" or "7pm" -> minutes after midnight.
    static func hhmm(_ text: String) -> Int? {
        let t = text.lowercased().trimmingCharacters(in: .whitespaces)
        guard let re = try? NSRegularExpression(pattern: #"^(\d{1,2})(?::(\d{2}))?\s*([ap]\.?m\.?)?$"#),
              let m = re.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        func g(_ i: Int) -> String? { Range(m.range(at: i), in: t).map { String(t[$0]) } }
        guard var h = Int(g(1) ?? "") else { return nil }
        let mins = Int(g(2) ?? "0") ?? 0
        if let ap = g(3) {
            guard (1...12).contains(h) else { return nil }
            h = h % 12 + (ap.hasPrefix("p") ? 12 : 0)
        }
        guard h <= 23, mins <= 59 else { return nil }
        return h * 60 + mins
    }

    static func night(_ cfg: [String: Any]) -> (Int, Int)? {
        let raw = cfg.table("display").str("night").trimmingCharacters(in: .whitespaces)
        guard !["", "off", "none"].contains(raw.lowercased()), let dash = raw.firstIndex(of: "-") else { return nil }
        guard let a = hhmm(String(raw[..<dash])), let b = hhmm(String(raw[raw.index(after: dash)...])), a != b else { return nil }
        return (a, b)
    }

    static func layoutMessage(_ cfg: [String: Any]) -> [String: Any] {
        let n = night(cfg)
        let wire = { (s: String) in s == "screen_off" ? "off" : s }
        var msg: [String: Any] = [
            "type": "layout", "pages": enabled(cfg).map { $0 == "internet" ? "network" : $0 }, "ordered": true,
            "nav": nav(cfg), "pc_sleep": wire(pcSleepMode(cfg)),
            "night_start": n?.0 ?? -1, "night_end": n?.1 ?? -1, "night_style": wire(nightStyle(cfg)),
        ]
        let display = cfg.table("display")
        if display["screen_off_minutes"] != nil, !(display["screen_off_minutes"] is Bool) {
            msg["screen_off_min"] = max(0, min(display.int("screen_off_minutes"), 240))
        }
        return msg
    }

    // ---- Home ----

    static let widgets = ["clock", "ai", "events", "weather", "media", "stats", "printer", "game", "internet", "github"]
    static let widgetAliases = ["claude": "ai", "net": "internet", "network": "internet"]
    static let cols = 5, rows = 3
    static let sizes: [String: (ClosedRange<Int>, ClosedRange<Int>)] = [
        "clock": (2...5, 1...2), "ai": (1...5, 1...1), "events": (2...5, 1...3), "weather": (1...5, 1...1),
        "media": (2...5, 1...1), "stats": (1...5, 1...1), "printer": (2...5, 1...1), "game": (2...5, 1...1),
        "internet": (1...5, 1...1), "github": (2...5, 1...2),
    ]

    static func widget(_ n: Any) -> String {
        let s = String(describing: n).trimmingCharacters(in: .whitespaces).lowercased()
        return widgetAliases[s] ?? s
    }

    static func columns(_ cfg: [String: Any]) -> ([String], [String]) {
        let home = cfg.table("home")
        let rightDefault = cfg.tables("printers").isEmpty ? ["weather", "media", "stats"] : ["weather", "media", "printer"]
        func column(_ k: String, _ d: [String]) -> [String] {
            guard let v = home[k] as? [Any] else { return d }
            var out: [String] = []
            for x in v { let w = widget(x); if widgets.contains(w) && !out.contains(w) { out.append(w) } }
            return out
        }
        let left = column("left", ["ai", "events"])
        return (left, column("right", rightDefault).filter { !left.contains($0) })
    }

    static func fits(_ grid: [[String: Any]], _ it: [String: Any]) -> Bool {
        let name = it["widget"] as! String
        guard let (ws, hs) = sizes[name] else { return false }
        let x = it["x"] as! Int, y = it["y"] as! Int, w = it["w"] as! Int, h = it["h"] as! Int
        guard ws.contains(w), hs.contains(h), x >= 0, y >= 0, x + w <= cols, y + h <= rows else { return false }
        for g in grid {
            let gx = g["x"] as! Int, gy = g["y"] as! Int, gw = g["w"] as! Int, gh = g["h"] as! Int
            if x < gx + gw && gx < x + w && y < gy + gh && gy < y + h { return false }
        }
        return true
    }

    static func homeGrid(_ cfg: [String: Any]) -> [[String: Any]] {
        guard let raw = cfg.table("home")["grid"] as? [Any] else {
            let (left, right) = columns(cfg)
            var grid: [[String: Any]] = []
            for (x, w, col) in [(0, 3, left), (3, 2, right)] {
                var y = 0
                let c = col.filter { sizes[$0] != nil }
                for (i, name) in c.enumerated() {
                    if y >= rows { break }
                    var h = name == "events" && i == c.count - 1 ? rows - y : 1
                    h = min(h, sizes[name]!.1.upperBound)
                    if sizes[name]!.0.contains(w) { grid.append(["widget": name, "x": x, "y": y, "w": w, "h": h]) }
                    y += h
                }
            }
            return grid
        }
        var good: [[String: Any]] = []
        for e in raw {
            guard let e = e as? [String: Any] else { continue }
            let it: [String: Any] = ["widget": widget(e["widget"] ?? ""), "x": e.int("x"), "y": e.int("y"),
                                     "w": e.int("w", 1), "h": e.int("h", 1)]
            if fits(good, it) { good.append(it) }
        }
        return good
    }

    static func homeMessage(_ cfg: [String: Any]) -> [String: Any] {
        let wire = ["ai": "claude", "internet": "net"]
        let grid = homeGrid(cfg).map { g -> [String: Any] in
            var g = g; let w = g["widget"] as! String; g["widget"] = wire[w] ?? w; return g
        }
        let byY = grid.sorted { ($0["y"] as! Int) < ($1["y"] as! Int) }
        return ["type": "home", "left": byY.filter { ($0["x"] as! Int) < 3 }.map { $0["widget"]! },
                "right": byY.filter { ($0["x"] as! Int) >= 3 }.map { $0["widget"]! },
                "header": cfg.table("home").bool("header", true), "grid": grid]
    }
}

// MARK: - shortcut tiles (deskhub/shortcuts.py)

enum Tiles {
    static let maxTiles = 12
    static let actions: Set<String> = ["keys", "run", "open", "media", "volume", "lock", "mic", "shortcut"]

    static func state(_ t: [String: Any]) -> String {
        if let raw = t["state"] {
            let st = String(describing: raw).trimmingCharacters(in: .whitespaces).lowercased()
            if ["", "none", "off"].contains(st) { return "" }
            if st != "auto" { return ["mic_mute", "speaker_mute"].contains(st) ? st : "" }
        }
        let action = t.str("action"), target = t.str("target"), icon = t.str("icon")
        if action == "volume" && target == "mute" { return "speaker_mute" }
        if action == "mic" || ["mic", "mic_off", "mic_none"].contains(icon) { return "mic_mute" }
        return ""
    }

    static func load(_ cfg: [String: Any]) -> [[String: Any]] {
        let items = cfg["shortcuts"] != nil ? cfg.tables("shortcuts") : cfg.tables("tiles")
        return items.prefix(maxTiles).map { t in
            ["label": Engine.ascii(t.str("label"), 30), "icon": t.str("icon", "apps"), "color": t.str("color", "#2b2f3a"),
             "action": t.str("action"), "target": t.str("target"), "state": state(t)]
        }
    }
}

// MARK: - key combinations ("cmd+shift+4")

enum Keys {
    struct Unknown: Error, CustomStringConvertible { let key: String, combo: String
        var description: String { "unknown key '\(key)' in '\(combo)'" } }

    static let aliases = ["win": "cmd", "windows": "cmd", "command": "cmd", "control": "ctrl", "escape": "esc",
                          "return": "enter", "del": "delete", "pgup": "page_up", "pgdn": "page_down",
                          "option": "alt", "opt": "alt"]

    static let modifiers: [String: (CGKeyCode, CGEventFlags)] = [
        "cmd": (CGKeyCode(kVK_Command), .maskCommand), "shift": (CGKeyCode(kVK_Shift), .maskShift),
        "ctrl": (CGKeyCode(kVK_Control), .maskControl), "alt": (CGKeyCode(kVK_Option), .maskAlternate),
    ]

    static let named: [String: Int] = [
        "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space, "esc": kVK_Escape, "delete": kVK_ForwardDelete,
        "backspace": kVK_Delete, "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "page_up": kVK_PageUp, "page_down": kVK_PageDown,
        "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5, "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8,
        "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12, "f13": kVK_F13, "f14": kVK_F14, "f15": kVK_F15,
        "f16": kVK_F16, "f17": kVK_F17, "f18": kVK_F18, "f19": kVK_F19, "f20": kVK_F20,
    ]

    static let chars: [Character: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
        "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
        "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
        "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
        "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
        "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
    ]

    struct NotTrusted: Error, CustomStringConvertible {
        var description: String {
            "DeskHub needs Accessibility to press keys: System Settings > Privacy & Security > Accessibility, turn DeskHub on " +
            "(after an update, remove the old DeskHub entry and add /Applications/DeskHub.app again)"
        }
    }

    /// Press a combination like "cmd+shift+4" (needs Accessibility for DeskHub).
    static func press(_ combo: String) throws {
        // Without Accessibility, macOS drops the keys without a word; say so, and let
        // macOS offer to open the setting (it asks once per launch).
        if !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            throw NotTrusted()
        }
        var flags: CGEventFlags = []
        var mods: [CGKeyCode] = []
        var key: CGKeyCode?
        for raw in combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+") {
            let part = aliases[String(raw)] ?? String(raw)
            if let (code, flag) = modifiers[part] { flags.insert(flag); mods.append(code) }
            else if let k = named[part] { key = CGKeyCode(k) }
            else if part.count == 1, let k = chars[part.first!] { key = CGKeyCode(k) }
            else { throw Unknown(key: part, combo: combo) }
        }
        let src = CGEventSource(stateID: .hidSystemState)
        var held: CGEventFlags = []
        for (code, flag) in zip(mods, mods.map { c in modifiers.values.first { $0.0 == c }!.1 }) {
            held.insert(flag)
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true); e?.flags = held; e?.post(tap: .cghidEventTap)
        }
        if let key {
            let d = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true); d?.flags = flags; d?.post(tap: .cghidEventTap)
            let u = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false); u?.flags = flags; u?.post(tap: .cghidEventTap)
        }
        for code in mods.reversed() {
            held.remove(modifiers.values.first { $0.0 == code }!.1)
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false); e?.flags = held; e?.post(tap: .cghidEventTap)
        }
    }
}
