import Foundation

/// The Home Assistant page: entities placed on a 6 x 4 grid ([homeassistant] grid in
/// config.toml), kept live over Home Assistant's WebSocket API and sent to the hub as
/// {"type":"ha",...}. A tap on the board comes back as ha_tap / ha_level / ha_temp.
/// The long-lived access token lives in the login keychain, never in config.toml.
final class HomeAssistant: NSObject, @unchecked Sendable, URLSessionWebSocketDelegate {
    static let shared = HomeAssistant()
    static let service = "deskhub-homeassistant"
    static let cols = 6, rows = 4

    struct Item { var entity: String, x: Int, y: Int, w: Int, h: Int, name: String, icon: String, color: String }

    private let q = DispatchQueue(label: "deskhub.homeassistant")
    private var session: URLSession!
    private var task: URLSessionWebSocketTask?
    private var items: [Item] = []
    private var url = ""
    private var states: [String: (state: String, attrs: [String: Any])] = [:]
    private var nextId = 1
    private var subscribed: [String] = []
    private var online = false
    private var lastError = ""
    private var retry = 2.0
    private var generation = 0          // bumps on every (re)connect, so stale callbacks are ignored
    private var pendingSend = false
    private var sentJSON = ""

    func start() {
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        q.async {
            HubBridge.shared.own("ha")
            HubBridge.shared.onHub("ha_tap") { m in HomeAssistant.shared.q.async { HomeAssistant.shared.tap(m.int("i", -1)) } }
            HubBridge.shared.onHub("ha_level") { m in
                HomeAssistant.shared.q.async { HomeAssistant.shared.level(m.int("i", -1), m.int("level", -1)) }
            }
            HubBridge.shared.onHub("ha_temp") { m in
                HomeAssistant.shared.q.async { HomeAssistant.shared.temp(m.int("i", -1), m.int("delta", 0)) }
            }
            HubBridge.shared.onReady { HomeAssistant.shared.q.async { HomeAssistant.shared.sentJSON = ""; HomeAssistant.shared.push() } }
            ConfigStore.shared.onChange { _, _ in HomeAssistant.shared.q.async { HomeAssistant.shared.reload() } }
            self.reload()
        }
    }

    /// The token changed on the settings page: connect again with it.
    func reconnect() { q.async { self.lastError = ""; self.disconnect(); self.reload(force: true) } }

    var status: [String: Any] {
        q.sync {
            ["configured": !url.isEmpty, "token": Keychain.exists(service: Self.service, account: "token"),
             "online": online, "error": lastError, "url": url]
        }
    }

    // MARK: config

    static func baseURL(_ cfg: [String: Any]) -> String {
        var u = cfg.table("homeassistant").str("url").trimmingCharacters(in: .whitespaces)
        while u.hasSuffix("/") { u.removeLast() }
        return u
    }

    static func items(_ cfg: [String: Any]) -> [Item] {
        var out: [Item] = []
        for e in cfg.table("homeassistant")["grid"] as? [Any] ?? [] {
            guard let e = e as? [String: Any] else { continue }
            let it = Item(entity: e.str("entity").trimmingCharacters(in: .whitespaces).lowercased(), x: e.int("x"), y: e.int("y"),
                          w: e.int("w", 1), h: e.int("h", 1), name: e.str("name"), icon: e.str("icon"), color: e.str("color"))
            if fits(out, it) { out.append(it) }
        }
        return out
    }

    static func fits(_ grid: [Item], _ it: Item) -> Bool {
        guard it.entity.contains("."), it.x >= 0, it.y >= 0, it.w >= 1, it.h >= 1, it.x + it.w <= cols, it.y + it.h <= rows else { return false }
        return !grid.contains { g in it.x < g.x + g.w && g.x < it.x + it.w && it.y < g.y + g.h && g.y < it.y + it.h }
    }

    private func reload(force: Bool = false) {
        let cfg = Engine.config
        let newURL = Self.baseURL(cfg)
        items = Self.items(cfg)
        let wanted = Array(Set(items.map { $0.entity })).sorted()
        if newURL != url || force {
            url = newURL
            disconnect()
            if !url.isEmpty && !items.isEmpty { connect() }
        } else if task == nil, !url.isEmpty, !items.isEmpty {
            connect()
        } else if wanted != subscribed, online {
            subscribe()          // entities added or removed: a new subscription with the new list
        }
        schedulePush()
    }

    // MARK: WebSocket

    private func wsURL() -> URL? {
        guard var c = URLComponents(string: url), let scheme = c.scheme?.lowercased() else { return nil }
        c.scheme = scheme == "https" ? "wss" : "ws"
        c.path = (c.path.hasSuffix("/") ? String(c.path.dropLast()) : c.path) + "/api/websocket"
        return c.url
    }

    private func connect() {
        guard let u = wsURL() else { lastError = "the address doesn't look like http://homeassistant.local:8123"; return }
        guard Keychain.exists(service: Self.service, account: "token") else { lastError = "no token yet"; return }
        generation += 1
        let gen = generation
        let t = session.webSocketTask(with: u)
        t.maximumMessageSize = 8 * 1024 * 1024
        task = t
        t.resume()
        receive(t, gen)
    }

    private func disconnect() {
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        subscribed = []
        if online { online = false; schedulePush() }
    }

    private func receive(_ t: URLSessionWebSocketTask, _ gen: Int) {
        t.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard gen == self.generation else { return }
                switch result {
                case .failure(let e):
                    self.failed("connection lost: \(e.localizedDescription)")
                case .success(let msg):
                    var data: Data?
                    switch msg {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: break
                    }
                    if let data, let o = try? JSONSerialization.jsonObject(with: data) { self.handle(o) }
                    if gen == self.generation { self.receive(t, gen) }
                }
            }
        }
    }

    private func failed(_ why: String) {
        let wasOnline = online
        if lastError != why || wasOnline { Engine.log("Home Assistant: \(why)", level: "WARNING", "homeassistant") }
        lastError = why
        disconnect()
        let gen = generation
        q.asyncAfter(deadline: .now() + retry) { [weak self] in
            guard let self, gen == self.generation, self.task == nil, !self.url.isEmpty, !self.items.isEmpty else { return }
            self.connect()
        }
        retry = min(retry * 2, 60)
    }

    private func sendWS(_ obj: [String: Any]) {
        guard let t = task, let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        t.send(.string(String(decoding: d, as: UTF8.self))) { _ in }
    }

    private func handle(_ any: Any) {
        // Home Assistant may batch messages into one JSON array.
        if let list = any as? [Any] { list.forEach(handle); return }
        guard let m = any as? [String: Any] else { return }
        switch m.str("type") {
        case "auth_required":
            guard let token = Keychain.get(service: Self.service, account: "token") else { failed("no token yet"); return }
            sendWS(["type": "auth", "access_token": token])
        case "auth_ok":
            online = true
            retry = 2
            lastError = ""
            Engine.log("Home Assistant: connected (\(m.str("ha_version")))", "homeassistant")
            sendWS(["type": "supported_features", "id": takeId(), "features": ["coalesce_messages": 1]])
            subscribe()
            schedulePush()
        case "auth_invalid":
            lastError = "Home Assistant didn't accept the token"
            Engine.log("Home Assistant: \(lastError)", level: "WARNING", "homeassistant")
            disconnect()          // no retry: a new token comes from the settings page
        case "event":
            if let ev = m["event"] as? [String: Any] { applyEntities(ev) }
        case "result":
            if m["success"] as? Bool == false {
                let err = (m["error"] as? [String: Any])?.str("message") ?? "error"
                Engine.log("Home Assistant: \(err)", level: "WARNING", "homeassistant")
            }
        default: break
        }
    }

    private func takeId() -> Int { nextId += 1; return nextId }

    private func subscribe() {
        let wanted = Array(Set(items.map { $0.entity })).sorted()
        subscribed = wanted
        guard !wanted.isEmpty else { return }
        states = states.filter { wanted.contains($0.key) }
        sendWS(["id": takeId(), "type": "subscribe_entities", "entity_ids": wanted])
    }

    /// subscribe_entities events: "a" full states, "c" changes ("+" set, "-" removed attributes), "r" removed.
    private func applyEntities(_ ev: [String: Any]) {
        for (id, v) in ev["a"] as? [String: Any] ?? [:] {
            guard let v = v as? [String: Any] else { continue }
            states[id] = (Self.stateText(v["s"]), v["a"] as? [String: Any] ?? [:])
        }
        for (id, v) in ev["c"] as? [String: Any] ?? [:] {
            guard let v = v as? [String: Any], var cur = states[id] else { continue }
            if let plus = v["+"] as? [String: Any] {
                if let s = plus["s"] { cur.state = Self.stateText(s) }
                for (k, a) in plus["a"] as? [String: Any] ?? [:] { cur.attrs[k] = a }
            }
            if let minus = v["-"] as? [String: Any] {
                for k in minus["a"] as? [String] ?? [] { cur.attrs.removeValue(forKey: k) }
            }
            states[id] = cur
        }
        for id in ev["r"] as? [String] ?? [] { states.removeValue(forKey: id) }
        schedulePush()
    }

    private static func stateText(_ v: Any?) -> String { v.map { String(describing: $0) } ?? "unknown" }

    // MARK: actions from the board

    private func callService(_ domain: String, _ service: String, _ entity: String, _ data: [String: Any] = [:]) {
        guard online else { return }
        Engine.log("Home Assistant: \(domain).\(service) \(entity)", "homeassistant")
        sendWS(["id": takeId(), "type": "call_service", "domain": domain, "service": service,
                "target": ["entity_id": entity], "service_data": data])
    }

    private func tap(_ i: Int) {
        guard items.indices.contains(i) else { return }
        let e = items[i].entity
        let domain = String(e.split(separator: ".").first ?? "")
        let st = states[e]?.state ?? ""
        switch domain {
        case "light", "switch", "fan", "input_boolean", "automation", "siren", "humidifier", "media_player", "vacuum", "group":
            if domain == "media_player" { callService(domain, "media_play_pause", e) }
            else if domain == "vacuum" { callService(domain, st == "cleaning" ? "return_to_base" : "start", e) }
            else { callService(domain, "toggle", e) }
        case "cover": callService(domain, "toggle", e)
        case "lock": callService(domain, st == "locked" ? "unlock" : "lock", e)
        case "script": callService(domain, "turn_on", e)
        case "scene": callService(domain, "turn_on", e)
        case "button", "input_button": callService(domain, "press", e)
        default: break                       // sensors: nothing to do
        }
    }

    private func level(_ i: Int, _ pct: Int) {
        guard items.indices.contains(i), (0...100).contains(pct) else { return }
        let e = items[i].entity
        if e.hasPrefix("light.") {
            pct == 0 ? callService("light", "turn_off", e) : callService("light", "turn_on", e, ["brightness_pct": pct])
        } else if e.hasPrefix("cover.") {
            callService("cover", "set_cover_position", e, ["position": pct])
        } else if e.hasPrefix("fan.") {
            callService("fan", "set_percentage", e, ["percentage": pct])
        } else if e.hasPrefix("media_player.") {
            callService("media_player", "volume_set", e, ["volume_level": Double(pct) / 100])
        }
    }

    private func temp(_ i: Int, _ delta: Int) {
        guard items.indices.contains(i), delta != 0, let s = states[items[i].entity] else { return }
        let step = (s.attrs["target_temp_step"] as? NSNumber)?.doubleValue ?? 0.5
        guard let t = (s.attrs["temperature"] as? NSNumber)?.doubleValue else { return }
        var v = t + Double(delta) * step
        if let lo = (s.attrs["min_temp"] as? NSNumber)?.doubleValue { v = max(lo, v) }
        if let hi = (s.attrs["max_temp"] as? NSNumber)?.doubleValue { v = min(hi, v) }
        // Show the new target at once; the real state follows.
        states[items[i].entity]?.attrs["temperature"] = v
        schedulePush()
        callService("climate", "set_temperature", items[i].entity, ["temperature": v])
    }

    // MARK: to the hub

    private func schedulePush() {
        guard !pendingSend else { return }
        pendingSend = true
        q.asyncAfter(deadline: .now() + 0.15) { self.pendingSend = false; self.push() }
    }

    private func push() {
        let cards: [[String: Any]] = items.map { card($0) }
        let msg: [String: Any] = ["type": "ha", "online": online, "configured": !url.isEmpty, "cols": Self.cols, "rows": Self.rows,
                                  "items": cards]
        guard let d = try? JSONSerialization.data(withJSONObject: msg, options: [.sortedKeys]) else { return }
        let s = String(decoding: d, as: UTF8.self)
        if s == sentJSON { return }
        sentJSON = s
        HubBridge.shared.send(json: msg)
    }

    /// One card: where it goes, what it shows and how the board draws it.
    /// kind: "toggle" (tap toggles), "light" (toggle + brightness), "level" (cover/fan: toggle + %),
    /// "climate" (+/- target), "button" (tap runs it), "sensor" (shows a value).
    private func card(_ it: Item) -> [String: Any] {
        let domain = String(it.entity.split(separator: ".").first ?? "")
        let s = states[it.entity]
        let attrs = s?.attrs ?? [:]
        let st = s?.state ?? (online ? "unknown" : "")
        let devClass = attrs.str("device_class")
        let avail = s != nil && st != "unavailable"
        var kind = "sensor", on = false, value = Self.pretty(st), level = -1
        var extra: [String: Any] = [:]
        switch domain {
        case "light":
            kind = "light"; on = st == "on"
            if on, let b = (attrs["brightness"] as? NSNumber)?.doubleValue { level = Int((b / 255 * 100).rounded()) }
            value = on ? (level >= 0 ? "\(level)%" : "On") : "Off"
        case "switch", "input_boolean", "automation", "siren", "humidifier", "group":
            kind = "toggle"; on = st == "on"; value = on ? "On" : "Off"
        case "fan":
            kind = "level"; on = st == "on"
            if let p = (attrs["percentage"] as? NSNumber)?.intValue, on { level = p }
            value = on ? (level >= 0 ? "\(level)%" : "On") : "Off"
        case "cover":
            kind = "level"; on = ["open", "opening"].contains(st)
            if let p = (attrs["current_position"] as? NSNumber)?.intValue { level = p }
            value = Self.pretty(st) + (level >= 0 && st == "open" && level < 100 ? " \(level)%" : "")
        case "lock":
            kind = "toggle"; on = st == "unlocked"; value = Self.pretty(st)
        case "media_player":
            kind = "toggle"; on = st == "playing"
            let title = attrs.str("media_title")
            value = on && !title.isEmpty ? title : Self.pretty(st)
            if let v = (attrs["volume_level"] as? NSNumber)?.doubleValue { level = Int((v * 100).rounded()) }
        case "vacuum":
            kind = "toggle"; on = st == "cleaning"; value = Self.pretty(st)
        case "climate":
            kind = "climate"; on = st != "off"
            let cur = (attrs["current_temperature"] as? NSNumber)?.doubleValue
            let target = (attrs["temperature"] as? NSNumber)?.doubleValue
            value = cur.map { Self.num($0) + "\u{00B0}" } ?? Self.pretty(st)
            if let target { extra["target"] = Self.txt(Self.num(target) + "\u{00B0}") }
            extra["sub"] = Self.txt(on ? Self.pretty(attrs.str("hvac_action", st)) : "Off", 30)
        case "script":
            kind = "button"; on = st == "on"; value = on ? "Running" : "Run"
        case "scene":
            kind = "button"; value = "Activate"
        case "button", "input_button":
            kind = "button"; value = "Press"
        case "binary_sensor":
            on = st == "on"; value = Self.binaryText(devClass, on)
        case "person", "device_tracker":
            on = st == "home"; value = st == "home" ? "Home" : st == "not_home" ? "Away" : Self.pretty(st)
        case "weather":
            let t = (attrs["temperature"] as? NSNumber)?.doubleValue
            value = (t.map { Self.num($0) + (attrs.str("temperature_unit")) } ?? "") + " " + Self.pretty(st)
        case "sun":
            value = st == "above_horizon" ? "Up" : "Down"
        default:
            if let d = Double(st), !st.isEmpty {
                value = Self.num(d)
                let unit = attrs.str("unit_of_measurement")
                if !unit.isEmpty { value += (unit == "%" || unit.hasPrefix("°") ? "" : " ") + unit }
            }
        }
        if !avail { value = s == nil ? (online ? "Not found" : "") : "Unavailable"; on = false }
        var c = base(it, domain, devClass, attrs, avail)
        c["kind"] = kind; c["on"] = on; c["value"] = Self.txt(value, 40); c["level"] = level
        for (k, v) in extra { c[k] = v }
        return c
    }

    private func base(_ it: Item, _ domain: String, _ devClass: String, _ attrs: [String: Any], _ avail: Bool) -> [String: Any] {
        let name = it.name.isEmpty ? (attrs.str("friendly_name").isEmpty ? it.entity : attrs.str("friendly_name")) : it.name
        let iconName = it.icon.isEmpty ? Self.iconName(domain, devClass, attrs.str("icon"), on: false) : it.icon
        let color = it.color.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil ? it.color : Self.defaultColor(domain)
        return ["x": it.x, "y": it.y, "w": it.w, "h": it.h, "name": Self.txt(name, 40),
                "glyph": Self.glyphs[iconName] ?? Self.glyphs["home"]!, "color": color, "avail": avail]
    }

    /// The hub's fonts are ASCII plus the degree sign.
    static func txt(_ s: String, _ limit: Int = 40) -> String {
        Engine.ascii(s.replacingOccurrences(of: "\u{00B0}", with: "~deg~"), limit + 8).replacingOccurrences(of: "~deg~", with: "\u{00B0}")
            .prefix(limit).description
    }

    static func pretty(_ s: String) -> String {
        let t = s.replacingOccurrences(of: "_", with: " ")
        return t.prefix(1).uppercased() + t.dropFirst()
    }

    static func num(_ d: Double) -> String {
        if d == d.rounded() && abs(d) < 1e9 { return String(Int(d)) }
        return abs(d) >= 100 ? String(Int(d.rounded())) : String(format: "%.1f", d)
    }

    static func binaryText(_ cls: String, _ on: Bool) -> String {
        switch cls {
        case "door", "window", "opening", "garage_door": return on ? "Open" : "Closed"
        case "motion", "occupancy", "presence", "moving": return on ? "Detected" : "Clear"
        case "moisture": return on ? "Wet" : "Dry"
        case "smoke", "gas", "carbon_monoxide", "problem", "safety", "tamper": return on ? "Alert" : "OK"
        case "lock": return on ? "Unlocked" : "Locked"
        case "connectivity": return on ? "Connected" : "Offline"
        case "battery": return on ? "Low" : "OK"
        case "plug", "power", "running": return on ? "On" : "Off"
        default: return on ? "On" : "Off"
        }
    }

    static func defaultColor(_ domain: String) -> String {
        switch domain {
        case "light": return "#ffb224"
        case "switch", "input_boolean", "fan", "automation", "group": return "#6cb4ff"
        case "climate": return "#ff8a4c"
        case "cover", "lock": return "#b49cff"
        case "media_player": return "#3dd68c"
        case "script", "scene", "button", "input_button": return "#5ed3c6"
        default: return "#9aa0aa"
        }
    }

    /// A Material icon for an entity: its mdi icon when there's a close match, else by domain and device class.
    static func iconName(_ domain: String, _ cls: String, _ mdi: String, on: Bool) -> String {
        let m = mdi.replacingOccurrences(of: "mdi:", with: "")
        let mdiMap: [(String, String)] = [("lightbulb", "lightbulb"), ("lamp", "lightbulb"), ("ceiling-light", "lightbulb"), ("led", "lightbulb"),
            ("fan", "air"), ("thermometer", "thermostat"), ("thermostat", "thermostat"), ("water", "water_drop"), ("humidity", "water_drop"),
            ("power-plug", "outlet"), ("power-socket", "outlet"), ("flash", "bolt"), ("lightning", "bolt"), ("television", "tv"), ("tv", "tv"),
            ("speaker", "speaker"), ("music", "music_note"), ("lock", "lock"), ("door", "door_front"), ("window", "window"), ("blinds", "blinds"),
            ("curtain", "curtains"), ("garage", "garage"), ("robot-vacuum", "cleaning_services"), ("motion", "directions_run"),
            ("walk", "directions_run"), ("account", "person"), ("home", "home"), ("air-conditioner", "ac_unit"), ("snowflake", "ac_unit"),
            ("fire", "local_fire_department"), ("radiator", "whatshot"), ("weather", "wb_sunny"), ("sun", "wb_sunny"), ("cctv", "videocam"),
            ("camera", "videocam"), ("router", "router"), ("wifi", "router"), ("battery", "battery_full"), ("palette", "palette"),
            ("kettle", "kitchen"), ("coffee", "kitchen"), ("fridge", "kitchen"), ("bell", "notifications"), ("molecule-co2", "co2")]
        if !m.isEmpty, let hit = mdiMap.first(where: { m.contains($0.0) }) { return hit.1 }
        switch domain {
        case "light": return "lightbulb"
        case "switch": return cls == "outlet" ? "outlet" : "power"
        case "input_boolean": return "toggle_on"
        case "fan": return "air"
        case "climate": return "thermostat"
        case "cover": return cls == "garage" ? "garage" : cls == "curtain" ? "curtains" : cls == "window" ? "window" : "blinds"
        case "lock": return "lock"
        case "media_player": return cls == "tv" ? "tv" : "speaker"
        case "vacuum": return "cleaning_services"
        case "camera": return "videocam"
        case "person", "device_tracker": return "person"
        case "scene": return "palette"
        case "script": return "play_arrow"
        case "automation": return "auto_mode"
        case "button", "input_button": return "touch_app"
        case "weather": return "wb_sunny"
        case "sun": return "wb_twilight"
        case "siren": return "notifications"
        case "binary_sensor":
            switch cls {
            case "door", "garage_door", "opening": return "sensor_door"
            case "window": return "sensor_window"
            case "motion", "occupancy", "presence", "moving": return "directions_run"
            case "moisture": return "water"
            case "smoke", "gas", "carbon_monoxide", "heat": return "local_fire_department"
            case "connectivity": return "router"
            case "battery": return "battery_full"
            default: return "sensors"
            }
        default:
            switch cls {
            case "temperature": return "thermostat"
            case "humidity", "moisture": return "water_drop"
            case "power", "energy", "current", "voltage", "apparent_power": return "bolt"
            case "battery": return "battery_full"
            case "illuminance": return "light_mode"
            case "carbon_dioxide", "co2": return "co2"
            case "pressure", "atmospheric_pressure": return "speed"
            case "pm25", "pm10", "aqi", "volatile_organic_compounds": return "air"
            default: return "sensors"
            }
        }
    }

    /// Material Icons code points (checked against firmware/main/fonts/MaterialIcons-Regular.ttf).
    static let glyphs: [String: Int] = [
        "lightbulb": 0xe0f0, "toggle_on": 0xe9f6, "thermostat": 0xf076, "water_drop": 0xe798, "bolt": 0xea0b, "sensors": 0xe51e,
        "sensor_door": 0xf1b5, "sensor_window": 0xf1b4, "door_front": 0xeffd, "window": 0xf088, "directions_run": 0xe566,
        "lock": 0xe897, "lock_open": 0xe898, "blinds": 0xe286, "roller_shades": 0xec12, "curtains": 0xec1e, "air": 0xefd8,
        "speaker": 0xe32d, "tv": 0xe333, "play_circle": 0xe1c4, "person": 0xe7fd, "home": 0xe88a, "palette": 0xe40a,
        "smart_toy": 0xf06c, "touch_app": 0xe913, "videocam": 0xe04b, "cleaning_services": 0xf0ff, "wb_sunny": 0xe430,
        "cloud": 0xe2bd, "battery_full": 0xe1a4, "light_mode": 0xe518, "co2": 0xe7b0, "speed": 0xe9e4, "garage": 0xf011,
        "power": 0xe63c, "outlet": 0xf1d4, "kitchen": 0xeb47, "local_fire_department": 0xef55, "water": 0xf084,
        "notifications": 0xe7f4, "music_note": 0xe405, "wb_twilight": 0xe1c6, "ac_unit": 0xeb3b, "whatshot": 0xe80e,
        "router": 0xe328, "auto_mode": 0xec20, "play_arrow": 0xe037,
    ]

    // MARK: settings page

    /// GET {url}/api/ with the token: Home Assistant answers {"message":"API running."}.
    static func check(url: String, token: String) throws -> String {
        guard let u = URL(string: url + "/api/"), u.scheme?.hasPrefix("http") == true else {
            throw SettingsActions.Failure("the address looks like http://homeassistant.local:8123")
        }
        var req = URLRequest(url: u, timeoutInterval: 10)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (obj, status) = HTTP.json(req) else { throw SettingsActions.Failure("no answer from \(url)") }
        if status == 401 { throw SettingsActions.Failure("Home Assistant didn't accept the token") }
        guard status == 200 else { throw SettingsActions.Failure("Home Assistant answered \(status)") }
        var cfgReq = URLRequest(url: URL(string: url + "/api/config")!, timeoutInterval: 10)
        cfgReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let name = ((HTTP.json(cfgReq)?.0 as? [String: Any])?["location_name"] as? String) ?? ""
        _ = obj
        return name
    }

    /// Every entity, for the settings page's picker: id, name, domain, state, icon.
    static func entities(url: String, token: String) throws -> [[String: Any]] {
        guard let u = URL(string: url + "/api/states") else { throw SettingsActions.Failure("set the address first") }
        var req = URLRequest(url: u, timeoutInterval: 20)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (obj, status) = HTTP.json(req) else { throw SettingsActions.Failure("no answer from \(url)") }
        if status == 401 { throw SettingsActions.Failure("Home Assistant didn't accept the token") }
        guard status == 200, let list = obj as? [[String: Any]] else { throw SettingsActions.Failure("Home Assistant answered \(status)") }
        return list.compactMap { e -> [String: Any]? in
            let id = e.str("entity_id")
            guard let dot = id.firstIndex(of: ".") else { return nil }
            let domain = String(id[..<dot])
            let a = e["attributes"] as? [String: Any] ?? [:]
            return ["id": id, "name": a.str("friendly_name").isEmpty ? id : a.str("friendly_name"), "domain": domain,
                    "state": e.str("state"), "unit": a.str("unit_of_measurement"),
                    "icon": iconName(domain, a.str("device_class"), a.str("icon"), on: false)]
        }.sorted { ($0["name"] as! String).localizedCaseInsensitiveCompare($1["name"] as! String) == .orderedAscending }
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        q.async { if webSocketTask === self.task { self.failed("Home Assistant closed the connection") } }
    }
}
