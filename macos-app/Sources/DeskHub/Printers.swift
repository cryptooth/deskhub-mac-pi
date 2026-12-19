import Foundation

/// Step 8, part 2: the printer page (`printer`). Bambu Lab printers over MQTT, on the
/// LAN (access code) or through the Bambu cloud (saved sign-in). Ported from printer.py.
final class Printers: @unchecked Sendable {
    static let shared = Printers()
    static let bambuService = "deskhub-bambu"
    static let maxPrinters = 4

    private let q = DispatchQueue(label: "deskhub.printers")
    private var workers: [PrinterWorker] = []
    private var timer: DispatchSourceTimer?
    private var lastKey = ""
    private var lastMsg: [String: Any]?
    private var sentAt = Date.distantPast
    private var configKey = ""

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("printer")
            HubBridge.shared.onReady { Printers.shared.q.async { if let m = Printers.shared.lastMsg { HubBridge.shared.send(json: m) } } }
            ConfigStore.shared.onChange { new, _ in Printers.shared.q.async { Printers.shared.configure(new) } }
            self.configure(Engine.config)
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 2, repeating: 2)
            t.setEventHandler { self.tick() }
            t.resume()
            self.timer = t
        }
    }

    private func configure(_ cfg: [String: Any]) {
        let entries = Pages.enabled(cfg).contains("printer") ? Array(cfg.tables("printers").prefix(Self.maxPrinters)) : []
        let key = (try? JSONSerialization.data(withJSONObject: entries, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        guard key != configKey else { return }
        configKey = key
        workers.forEach { $0.stop() }
        workers = entries.map { PrinterWorker(entry: $0, queue: q) }
        workers.forEach { $0.start() }
    }

    private func tick() {
        guard !workers.isEmpty else { return }
        let msg: [String: Any] = ["type": "printer", "printers": workers.map { $0.message() }]
        let key = (try? JSONSerialization.data(withJSONObject: msg, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        // On change (checked every 2 s) and at least every 30 s.
        if key != lastKey || Date().timeIntervalSince(sentAt) >= 30 {
            lastKey = key; sentAt = Date(); lastMsg = msg
            HubBridge.shared.send(json: msg)
        }
    }

    static func offline(_ name: String, _ model: String) -> [String: Any] {
        ["name": Engine.ascii(name, 24), "model": model, "online": false, "state": "OFFLINE", "pct": 0, "remaining_min": 0,
         "layer": 0, "layers": 0, "file": "", "nozzle": NSNull(), "nozzle_target": NSNull(), "bed": NSNull(),
         "bed_target": NSNull(), "chamber": NSNull(), "speed": "", "error": "", "ams": [Any]()]
    }
}

final class PrinterWorker {
    private let entry: [String: Any]
    private let q: DispatchQueue
    private let label: String
    private let kind: String
    private let serial: String
    private var client: MQTTClient?
    private var data: [String: Any] = [:]
    private var lastData = Date.distantPast
    private var connected = false
    private var stopped = false
    private var retry: TimeInterval = 2
    private var pushTimer: DispatchSourceTimer?
    private var warned = false

    static let models = ["00M": "X1C", "03W": "X1E", "01S": "P1P", "01P": "P1S", "030": "A1 mini", "039": "A1", "094": "H2D"]
    static let speeds = [1: "Silent", 2: "Standard", 3: "Sport", 4: "Ludicrous"]

    init(entry: [String: Any], queue: DispatchQueue) {
        self.entry = entry
        self.q = queue
        label = entry.str("name").isEmpty ? (entry.str("serial").isEmpty ? "Printer" : entry.str("serial")) : entry.str("name")
        let t = entry["type"] == nil ? "bambu_lan" : entry.str("type").trimmingCharacters(in: .whitespaces).lowercased()
        kind = ["local": "bambu_lan", "cloud": "bambu_cloud"][t] ?? t
        serial = entry.str("serial")
    }

    var model: String { Engine.ascii(entry.str("model").isEmpty ? (Self.models[String(serial.prefix(3))] ?? "") : entry.str("model"), 20) }

    func start() {
        guard ["bambu_lan", "bambu_cloud"].contains(kind), !serial.isEmpty else {
            Engine.log("printer \(label): type \(kind) isn't in the Mac app yet", level: "WARNING", "printer")
            return
        }
        connect()
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 300, repeating: 300)       // full report every 5 minutes
        t.setEventHandler { [weak self] in self?.pushall() }
        t.resume()
        pushTimer = t
    }

    func stop() {
        stopped = true
        pushTimer?.cancel()
        client?.close()
        client = nil
    }

    private func credentials() -> (host: String, user: String, password: String)? {
        if kind == "bambu_cloud" {
            let account = entry.str("account"), region = entry.str("region", "us")
            guard let token = Keychain.get(service: Printers.bambuService, account: account), !token.isEmpty else { return nil }
            let api = region == "cn" ? "https://api.bambulab.cn" : "https://api.bambulab.com"
            var req = URLRequest(url: URL(string: api + "/v1/design-user-service/my/preference")!, timeoutInterval: 20)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("bambu_network_agent/01.09.05.01", forHTTPHeaderField: "User-Agent")
            guard let (obj, _) = HTTP.json(req), let uid = (obj as? [String: Any])?["uid"] else { return nil }
            return (region == "cn" ? "cn.mqtt.bambulab.com" : "us.mqtt.bambulab.com", "u_\(uid)", token)
        }
        guard let code = Keychain.get(service: Printers.bambuService, account: "lan:\(serial)"), !code.isEmpty else { return nil }
        return (entry.str("host"), "bblp", code)
    }

    private func connect() {
        guard !stopped else { return }
        guard let cred = credentials() else {
            if !warned {
                warned = true
                Engine.log(kind == "bambu_cloud" ? "printer \(label): no Bambu sign-in saved (or it expired); sign in again in Settings"
                           : "printer \(label): no access code saved; add the printer again in Settings", level: "WARNING", "printer")
            }
            q.asyncAfter(deadline: .now() + 30) { [weak self] in self?.connect() }
            return
        }
        let c = MQTTClient(host: cred.host, clientID: "deskhub-\(serial.suffix(6))-\(Int.random(in: 1000...9999))",
                           user: cred.user, password: cred.password, verifyCert: kind == "bambu_cloud", queue: q)
        client = c
        c.onEvent = { [weak self, weak c] ev in
            guard let self, let c, self.client === c else { return }
            switch ev {
            case .connected:
                self.connected = true; self.retry = 2
                Engine.log("printer \(self.label): connected", "printer")
                c.subscribe("device/\(self.serial)/report")
                self.pushall()
            case .refused(let rc):
                if [4, 5].contains(rc) {
                    Engine.log(self.kind == "bambu_cloud" ? "printer \(self.label): Bambu cloud sign-in was rejected or expired"
                               : "printer \(self.label): the printer rejected the access code", level: "ERROR", "printer")
                    self.stopped = true
                }
            case .disconnected(let why):
                if self.connected { Engine.log("printer \(self.label): disconnected (\(why))", "printer") }
                self.connected = false
                self.client = nil
                let d = self.retry
                self.retry = min(self.retry * 2, 30)
                self.q.asyncAfter(deadline: .now() + d) { [weak self] in self?.connect() }
            case .message(_, let payload):
                if let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
                   let report = obj["print"] as? [String: Any] {
                    Self.merge(&self.data, report)
                    self.lastData = Date()
                }
            }
        }
        c.connect()
    }

    private func pushall() {
        guard connected else { return }
        client?.publish("device/\(serial)/request", "{\"pushing\":{\"sequence_id\":\"0\",\"command\":\"pushall\"}}")
    }

    /// Printers send partial updates: lists of {"id": ...} items merge item by item.
    static func merge(_ dst: inout [String: Any], _ src: [String: Any]) {
        for (k, v) in src {
            if let vd = v as? [String: Any], var od = dst[k] as? [String: Any] {
                merge(&od, vd); dst[k] = od
            } else if let va = v as? [Any], var oa = dst[k] as? [Any],
                      (va + oa).allSatisfy({ ($0 as? [String: Any])?["id"] != nil }) {
                for x in va.compactMap({ $0 as? [String: Any] }) {
                    if let i = oa.firstIndex(where: { "\(($0 as! [String: Any])["id"]!)" == "\(x["id"]!)" }) {
                        var o = oa[i] as! [String: Any]; merge(&o, x); oa[i] = o
                    } else { oa.append(x) }
                }
                dst[k] = oa
            } else {
                dst[k] = v
            }
        }
    }

    // MARK: the board's entry

    private static func num(_ v: Any?) -> Any {
        guard let v, !(v is Bool) else { return NSNull() }
        var f: Double?
        if let n = v as? NSNumber { f = n.doubleValue } else if let s = v as? String { f = Double(s) }
        guard let f, f.isFinite else { return NSNull() }
        let r = (f * 10).rounded() / 10
        return r == r.rounded() ? Int(r) as Any : r as Any
    }

    private static func int(_ v: Any?) -> Int {
        if let i = num(v) as? Int { return i }
        if let d = num(v) as? Double { return Int(d) }
        return 0
    }

    /// H2D packs temperatures: current in the low 16 bits, target in the high.
    private static func packed(_ v: Any?) -> (Any, Any) {
        if let n = v as? NSNumber, !(v is Bool), CFNumberIsFloatType(n) == false {
            let i = n.intValue
            return (num(i & 0xFFFF), num((i >> 16) & 0xFFFF))
        }
        return (num(v), NSNull())
    }

    private func temps(_ d: [String: Any]) -> [String: Any] {
        var out: [String: Any] = ["nozzle": Self.num(d["nozzle_temper"]), "nozzle_target": Self.num(d["nozzle_target_temper"]),
                                  "bed": Self.num(d["bed_temper"]), "bed_target": Self.num(d["bed_target_temper"]),
                                  "chamber": Self.num(d["chamber_temper"])]
        let dev = d["device"] as? [String: Any] ?? [:]
        let ext = dev["extruder"] as? [String: Any] ?? [:]
        let info = (ext["info"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
        if !info.isEmpty {
            let cur = (Self.int(ext["state"]) >> 4) & 0xF
            let pick = info.first { Self.int($0["id"]) == cur } ?? info[0]
            let (n, t) = Self.packed(pick["temp"])
            if !(n is NSNull) { out["nozzle"] = n }
            if !(t is NSNull) { out["nozzle_target"] = t }
        }
        for (key, section) in [("bed", "bed"), ("chamber", "ctc")] {
            if let sinfo = (dev[section] as? [String: Any])?["info"] as? [String: Any], out[key] is NSNull {
                let (n, t) = Self.packed(sinfo["temp"])
                out[key] = n
                if key == "bed" && out["bed_target"] is NSNull { out["bed_target"] = t }
            }
        }
        return out
    }

    private func ams(_ d: [String: Any]) -> [[String: Any]] {
        let ams = d["ams"] as? [String: Any] ?? [:]
        let now = "\(ams["tray_now"] ?? "")"
        var slots: [[String: Any]] = []
        let hex = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{6}([0-9a-fA-F]{2})?$")
        for (i, u) in (ams["ams"] as? [Any] ?? []).enumerated() {
            guard let unit = u as? [String: Any] else { continue }
            let uid = unit["id"] != nil ? Self.int(unit["id"]) : i
            for t in (unit["tray"] as? [Any] ?? []).compactMap({ $0 as? [String: Any] }) {
                let color = "\(t["tray_color"] ?? "")"
                let ok = hex.firstMatch(in: color, range: NSRange(color.startIndex..., in: color)) != nil
                let type = t["tray_type"] as? String ?? ""
                if !ok && type.isEmpty { continue }
                slots.append(["color": ok ? "#" + color.prefix(6).uppercased() : "#808080", "type": Engine.ascii(type, 12),
                              "active": now == String(uid * 4 + Self.int(t["id"]))])
            }
        }
        return Array(slots.prefix(8))
    }

    func message() -> [String: Any] {
        guard connected, lastData != .distantPast else { return Printers.offline(label, model) }
        let d = data
        var file = "\(d["subtask_name"] ?? d["gcode_file"] ?? "")".replacingOccurrences(of: "\\", with: "/")
        file = String(file.split(separator: "/").last ?? "")
        file = file.replacingOccurrences(of: #"(\.gcode)?\.3mf$|\.gcode$"#, with: "", options: [.regularExpression, .caseInsensitive])
        let code = Self.int(d["print_error"])
        let hexcode = String(format: "%08X", code)
        var msg: [String: Any] = [
            "name": Engine.ascii(label, 24), "model": model, "online": true,
            "state": Engine.ascii(("\(d["gcode_state"] ?? "IDLE")").uppercased(), 12),
            "pct": Self.int(d["mc_percent"]), "remaining_min": Self.int(d["mc_remaining_time"]),
            "layer": Self.int(d["layer_num"]), "layers": Self.int(d["total_layer_num"]),
            "file": Engine.ascii(file, 40), "speed": Self.speeds[Self.int(d["spd_lvl"])] ?? "",
            "error": code != 0 ? "Error \(hexcode.prefix(4))-\(hexcode.suffix(4))" : "", "ams": ams(d),
        ]
        msg.merge(temps(d)) { $1 }
        return msg
    }
}
