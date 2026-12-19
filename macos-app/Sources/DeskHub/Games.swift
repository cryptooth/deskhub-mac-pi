import AppKit
import Foundation

/// Step 8, part 4: the Games page (`steam`, `STM1` covers, `steam_launch`) for the
/// games in config.toml's [[games]] (custom_games.py): matched by process name (and
/// optionally command line text), with play time kept in ~/.deskhub/custom_games.json.
/// Steam's own library is read from the Windows registry, so it isn't on a Mac.
final class Games: @unchecked Sendable {
    static let shared = Games()
    static let idBase: UInt32 = 0xC000_0000

    private let q = DispatchQueue(label: "deskhub.games")
    private var timer: DispatchSourceTimer?
    private var games: [[String: Any]] = []
    private var state: [UInt32: (last: Int, total: Int)] = [:]
    private var running: UInt32 = 0
    private var startedAt = Date()
    private var savedAt = Date.distantPast
    private var snap: [String: Any] = [:]
    private var lastKey = ""
    private var sentAt = Date.distantPast
    private var frames: [String: Data] = [:]
    private var sentFrames = Set<String>()
    private let stateFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/custom_games.json")

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("steam")
            HubBridge.shared.ownBinary("STM1")
            HubBridge.shared.onHub("steam_launch") { m in
                let id = (m["appid"] as? NSNumber)?.uint32Value ?? 0
                Games.shared.q.async { Games.shared.launch(id) }
            }
            HubBridge.shared.onReady {
                Games.shared.q.async {
                    Games.shared.sentFrames = []
                    if !Games.shared.snap.isEmpty { HubBridge.shared.send(json: Games.shared.snap) }
                    Games.shared.sendFrames()
                }
            }
            ConfigStore.shared.onChange { new, _ in Games.shared.q.async { Games.shared.load(new) } }
            // Plex / Jellyfin sections aren't in the Mac app yet: the board hides them.
            HubBridge.shared.own("media_server")
            HubBridge.shared.ownBinary("ARS1")
            HubBridge.shared.onReady { HubBridge.shared.send(json: ["type": "media_server", "configured": false]) }
            if !Engine.config.tables("media_servers").isEmpty || !Engine.config.table("media").tables("servers").isEmpty {
                Engine.log("Plex / Jellyfin aren't in the Mac app yet", level: "WARNING", "media")
            }
            self.loadState()
            self.load(Engine.config)
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1, repeating: 2)
            t.setEventHandler { self.tick() }
            t.resume()
            self.timer = t
        }
    }

    static func gameID(_ name: String) -> UInt32 {
        idBase | (crc32(Data(name.trimmingCharacters(in: .whitespaces).lowercased().utf8)) & 0x3FFF_FFFF)
    }

    private func load(_ cfg: [String: Any]) {
        games = cfg.tables("games").compactMap { g in
            let name = g.str("name").trimmingCharacters(in: .whitespaces)
            var procs: [String] = []
            if let s = g["process"] as? String { procs = [s] } else { procs = g.strings("process") }
            procs = procs.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            guard !name.isEmpty, !procs.isEmpty else { return nil }
            return ["id": Self.gameID(name), "name": Engine.ascii(name, 40), "process": procs,
                    "match": g.str("match").trimmingCharacters(in: .whitespaces).lowercased(),
                    "image": g.str("image").trimmingCharacters(in: .whitespaces),
                    "launch": g.str("launch").trimmingCharacters(in: .whitespaces)]
        }
    }

    private func loadState() {
        guard let d = try? Data(contentsOf: stateFile), let o = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] else { return }
        for (k, v) in o { if let id = UInt32(k) { state[id] = (v.int("last"), v.int("total_s")) } }
    }

    private func saveState() {
        savedAt = Date()
        let o = Dictionary(uniqueKeysWithValues: state.map { (String($0.key), ["last": $0.value.last, "total_s": $0.value.total]) })
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: stateFile, options: .atomic) }
    }

    /// (process name, command line) of every process, names lowercased.
    private func processes() -> [(String, String)] {
        guard let out = Engine.run("/bin/ps", ["-axo", "comm=,args="], timeout: 5) else { return [] }
        return out.split(separator: "\n").map { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            let comm = s.split(separator: " ", maxSplits: 1).first.map(String.init) ?? s
            return ((comm as NSString).lastPathComponent.lowercased(), s.lowercased())
        }
    }

    private func findRunning() -> UInt32 {
        guard !games.isEmpty else { return 0 }
        for (name, cmd) in processes() {
            for g in games where (g["process"] as! [String]).contains(name) {
                let m = g["match"] as! String
                if m.isEmpty || cmd.contains(m) { return g["id"] as! UInt32 }
            }
        }
        return 0
    }

    private func tick() {
        guard !games.isEmpty else {
            if snap.isEmpty || snap["found"] as? Bool == true {
                snap = ["type": "steam", "found": false, "playing": NSNull(), "recent": [Any](), "friends": [Any]()]
                HubBridge.shared.send(json: snap)
            }
            return
        }
        let now = Date()
        let r = findRunning()
        if r != running {
            if running != 0 {
                var st = state[running] ?? (0, 0)
                st.total += max(0, Int(now.timeIntervalSince(startedAt))); st.last = Int(now.timeIntervalSince1970)
                state[running] = st; saveState()
            }
            running = r; startedAt = now
            if r != 0, let g = games.first(where: { $0["id"] as! UInt32 == r }) { Engine.log("custom game started: \(g["name"]!)", "games") }
        }
        var playing: Any = NSNull()
        if running != 0, let g = games.first(where: { $0["id"] as! UInt32 == running }) {
            var st = state[running] ?? (0, 0)
            st.last = Int(now.timeIntervalSince1970); state[running] = st
            if now.timeIntervalSince(savedAt) >= 60 { saveState() }
            let session = max(0, Int(now.timeIntervalSince(startedAt)))
            playing = ["appid": Int(running), "name": g["name"]!, "session_s": session, "total_min": (st.total + session) / 60]
        }
        let recent: [[String: Any]] = games.compactMap { g in
            let id = g["id"] as! UInt32
            guard id != running, let st = state[id], st.last > 0 else { return nil }
            return ["appid": Int(id), "name": g["name"]!, "last": st.last, "total_min": st.total / 60]
        }.sorted { ($0["last"] as! Int) > ($1["last"] as! Int) }.prefix(5).map { $0 }
        snap = ["type": "steam", "found": true, "playing": playing, "recent": recent, "friends": [Any]()]
        // The board counts the session clock itself: compare without it.
        var keyed = snap
        if var p = playing as? [String: Any] { p.removeValue(forKey: "session_s"); keyed["playing"] = p }
        let key = (try? JSONSerialization.data(withJSONObject: keyed, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        if key != lastKey || now.timeIntervalSince(sentAt) >= 60 {
            lastKey = key; sentAt = now
            HubBridge.shared.send(json: snap)
        }
        sendFrames()
    }

    // MARK: covers: STM1 | u32 appid | u16 w | u16 h | u16 kind | u16 0 | RGB565

    private static let sizes = [0: (340, 159), 1: (64, 96), 2: (96, 144)]   // header, thumb, portrait

    private func sendFrames() {
        guard snap["found"] as? Bool == true else { return }
        var wanted: [(UInt32, Int)] = []
        let recent = snap["recent"] as? [[String: Any]] ?? []
        if let p = snap["playing"] as? [String: Any], let id = p["appid"] as? Int { wanted += [(UInt32(id), 0), (UInt32(id), 1)] }
        else if let first = recent.first, let id = first["appid"] as? Int { wanted.append((UInt32(id), 1)) }
        wanted += recent.compactMap { ($0["appid"] as? Int).map { (UInt32($0), 2) } }
        for (id, kind) in wanted {
            let k = "\(id):\(kind)"
            if frames[k] == nil, let img = image(id), let f = Self.frame(id: id, kind: kind, image: img) { frames[k] = f }
            if let f = frames[k], !sentFrames.contains(k) { sentFrames.insert(k); HubBridge.shared.send(binary: f) }
        }
    }

    private func image(_ id: UInt32) -> Data? {
        guard let g = games.first(where: { $0["id"] as! UInt32 == id }), let src = g["image"] as? String, !src.isEmpty else { return nil }
        if src.hasPrefix("http://") || src.hasPrefix("https://"), let url = URL(string: src) {
            return HTTP.sync(URLRequest(url: url, timeoutInterval: 15)).flatMap { $0.1 == 200 ? $0.0 : nil }
        }
        return try? Data(contentsOf: URL(fileURLWithPath: NSString(string: src).expandingTildeInPath))
    }

    static func frame(id: UInt32, kind: Int, image: Data) -> Data? {
        guard let (w, h) = sizes[kind], let src = NSImage(data: image)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        // Crop to the frame's shape around the center.
        let want = Double(w) / Double(h), have = Double(src.width) / Double(src.height)
        var r = CGRect(x: 0, y: 0, width: src.width, height: src.height)
        if have > want { r.size.width = Double(src.height) * want; r.origin.x = (Double(src.width) - r.width) / 2 }
        else { r.size.height = Double(src.width) / want; r.origin.y = (Double(src.height) - r.height) / 2 }
        guard let cropped = src.cropping(to: r.integral) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
        var out = Data("STM1".utf8)
        func u16(_ v: Int) { out.append(UInt8(v & 0xff)); out.append(UInt8((v >> 8) & 0xff)) }
        out.append(contentsOf: [UInt8(id & 0xff), UInt8(id >> 8 & 0xff), UInt8(id >> 16 & 0xff), UInt8(id >> 24)])
        u16(w); u16(h); u16(kind); u16(0)
        var body = [UInt8](repeating: 0, count: w * h * 2)
        for i in 0..<(w * h) {
            let v = (UInt16(px[i * 4]) & 0xF8) << 8 | (UInt16(px[i * 4 + 1]) & 0xFC) << 3 | UInt16(px[i * 4 + 2]) >> 3
            body[i * 2] = UInt8(v & 0xff); body[i * 2 + 1] = UInt8(v >> 8)
        }
        out.append(contentsOf: body)
        return out
    }

    // MARK: launching (only games the board was shown)

    private func launch(_ id: UInt32) {
        var allowed = Set((snap["recent"] as? [[String: Any]] ?? []).compactMap { ($0["appid"] as? Int).map(UInt32.init) })
        if let p = snap["playing"] as? [String: Any], let i = p["appid"] as? Int { allowed.insert(UInt32(i)) }
        guard allowed.contains(id), let g = games.first(where: { $0["id"] as! UInt32 == id }),
              let target = g["launch"] as? String, !target.isEmpty else {
            Engine.log("game launch refused for \(id)", level: "WARNING", "games"); return
        }
        Engine.log("launching custom game \(g["name"]!): \(target)", "games")
        Board.open(target)
    }
}
