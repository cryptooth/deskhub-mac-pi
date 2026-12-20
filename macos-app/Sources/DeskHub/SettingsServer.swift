import CryptoKit
import Foundation
import Network

/// The settings page (configurator/server.py), served by the app on 127.0.0.1 with a
/// per-launch token. The page's files are in Contents/Resources/settings.
final class SettingsServer: @unchecked Sendable {
    static let shared = SettingsServer()

    private let q = DispatchQueue(label: "deskhub.settings")
    private var listener: NWListener?
    private(set) var port: UInt16 = 0
    private let token: String = {
        #if DEBUG
        // Development builds only: a fixed token so tests can open the page.
        if let t = ProcessInfo.processInfo.environment["DESKHUB_SETTINGS_TOKEN"], !t.isEmpty { return t }
        #endif
        var b = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return Data(b).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }()
    private let saveLock = NSLock()
    private static let maxBody = 1_000_000
    private static let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "css": "text/css; charset=utf-8",
                                "ttf": "font/ttf", "svg": "image/svg+xml", "json": "application/json"]

    var url: URL? { port == 0 ? nil : URL(string: "http://127.0.0.1:\(port)/#t=\(token)") }

    func start() {
        q.async {
            guard self.listener == nil else { return }
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            // The same port as last time when it's free, so an open page keeps working.
            let last = UInt16(UserDefaults.standard.integer(forKey: "settingsPort"))
            let l = (last > 0 ? try? NWListener(using: params, on: NWEndpoint.Port(rawValue: last)!) : nil) ?? (try? NWListener(using: params))
            guard let l else { Engine.log("settings page: can't listen", level: "ERROR", "settings"); return }
            l.newConnectionHandler = { c in SettingsServer.shared.accept(c) }
            l.stateUpdateHandler = { st in
                if case .ready = st, let p = l.port?.rawValue {
                    SettingsServer.shared.port = p
                    UserDefaults.standard.set(Int(p), forKey: "settingsPort")
                    SettingsServer.shared.advertise()
                    Engine.log("settings page on http://127.0.0.1:\(p)/", "settings")
                } else if case .failed(let e) = st {
                    Engine.log("settings page: \(e)", level: "ERROR", "settings")
                }
            }
            l.start(queue: self.q)
            self.listener = l
        }
    }

    /// For `deskhub-config` and the menu (same file the Python companion wrote).
    private func advertise() {
        let f = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/configurator.json")
        let d = try? JSONSerialization.data(withJSONObject: ["port": Int(port), "token": token, "pid": Int(getpid()), "live": true])
        try? d?.write(to: f, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
    }

    // MARK: HTTP/1.1, one request per connection

    private func accept(_ c: NWConnection) {
        c.start(queue: q)
        receive(c, Data())
    }

    private func receive(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, err in
            var buf = buf
            if let data { buf.append(data) }
            if err != nil || buf.count > Self.maxBody + 16384 { c.cancel(); return }
            guard let headEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
                if done { c.cancel() } else { self.receive(c, buf) }
                return
            }
            let head = String(decoding: buf[..<headEnd.lowerBound], as: UTF8.self)
            var lines = head.components(separatedBy: "\r\n")
            let reqLine = lines.removeFirst().split(separator: " ").map(String.init)
            var headers: [String: String] = [:]
            for l in lines { if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) } }
            let length = Int(headers["content-length"] ?? "0") ?? 0
            let body = buf[headEnd.upperBound...]
            if length > Self.maxBody { self.reply(c, 413, json: ["error": "too big"]); return }
            if body.count < length { if done { c.cancel() } else { self.receive(c, buf) }; return }
            guard reqLine.count >= 2 else { c.cancel(); return }
            let method = reqLine[0], path = String(reqLine[1].split(separator: "?", maxSplits: 1).first ?? "/")
            let bodyData = Data(body.prefix(length))
            // Saving and printer tests block: answer off the listener's queue.
            DispatchQueue.global().async { self.handle(c, method, path, headers, bodyData) }
        }
    }

    private func reply(_ c: NWConnection, _ code: Int, body: Data, type: String) {
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Too Large", 500: "Error"][code] ?? "OK"
        var h = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n"
        h += "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        c.send(content: Data(h.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    private func reply(_ c: NWConnection, _ code: Int, json: Any) {
        reply(c, code, body: (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8), type: "application/json")
    }

    private func authorised(_ h: [String: String]) -> Bool {
        let given = Data((h["x-deskhub-token"] ?? "").utf8), want = Data(token.utf8)
        return given.count == want.count && zip(given, want).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private func handle(_ c: NWConnection, _ method: String, _ path: String, _ h: [String: String], _ body: Data) {
        // A page on another site that points its name at 127.0.0.1 (DNS rebinding) sends its own name here.
        guard ["127.0.0.1:\(port)", "localhost:\(port)"].contains(h["host"] ?? "") else { return reply(c, 403, body: Data("forbidden".utf8), type: "text/plain") }
        if path.hasPrefix("/api/") {
            guard authorised(h) else { return reply(c, 401, json: ["error": "This page's link is out of date. Open settings again."]) }
            if method == "GET" && path == "/api/ping" { return reply(c, 200, json: ["ok": true]) }
            if method == "GET" && path == "/api/state" {
                do { return reply(c, 200, json: try state()) }
                catch { return reply(c, 500, json: ["error": "can't read config.toml: \(error)"]) }
            }
            guard method == "POST", path == "/api/save" || path == "/api/action" else { return reply(c, 404, json: ["error": "not found"]) }
            guard let obj = (try? JSONSerialization.jsonObject(with: body.isEmpty ? Data("{}".utf8) : body)) as? [String: Any] else {
                return reply(c, 400, json: ["error": "bad request"])
            }
            let (code, out) = path == "/api/save" ? save(obj) : action(obj)
            return reply(c, code, json: out)
        }
        guard method == "GET" else { return reply(c, 404, body: Data("not found".utf8), type: "text/plain") }
        var name = path == "/" ? "index.html" : String(path.dropFirst())
        var dir = "settings"
        if name.hasPrefix("fonts/") { dir = "settings/fonts"; name = String(name.dropFirst(6)) }
        guard !name.contains("/"), !name.contains("\\"), !name.hasPrefix("."),
              let base = Bundle.main.resourceURL?.appendingPathComponent(dir), let d = try? Data(contentsOf: base.appendingPathComponent(name)) else {
            return reply(c, 404, body: Data("not found".utf8), type: "text/plain")
        }
        reply(c, 200, body: d, type: Self.types[(name as NSString).pathExtension] ?? "application/octet-stream")
    }

    // MARK: API

    static func version(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    private func state() throws -> [String: Any] {
        let text = try String(contentsOf: AppSettings.configURL, encoding: .utf8)
        let cfg = try TOML.parse(text)
        return ["meta": SettingsModel.meta(cfg), "state": SettingsModel.read(cfg), "version": Self.version(text),
                "live": true, "can_restart": false, "path": AppSettings.configURL.path]
    }

    private func action(_ body: [String: Any]) -> (Int, [String: Any]) {
        let name = body["name"] as? String ?? ""
        let args = body["args"] as? [String: Any] ?? [:]
        if name == "restart" { return (200, ["message": "Changes are already in use."]) }
        do {
            if SettingsActions.writes.contains(name) {
                saveLock.lock(); defer { saveLock.unlock() }
                var out = try SettingsActions.run(name, args)
                ConfigStore.shared.reloadNow()
                let text = try String(contentsOf: AppSettings.configURL, encoding: .utf8)
                out["state"] = SettingsModel.read(try TOML.parse(text))
                out["version"] = Self.version(text)
                return (200, out)
            }
            return (200, try SettingsActions.run(name, args))
        } catch let f as SettingsActions.Failure {
            let m = f.message
            return (m == "no such action" ? 404 : 400, ["error": m.prefix(1).uppercased() + m.dropFirst() + "."])
        } catch {
            Engine.log("settings page: \(name) failed: \(error)", level: "ERROR", "settings")
            return (500, ["error": "That didn't work (\(error)). The log has more."])
        }
    }

    private func save(_ body: [String: Any]) -> (Int, [String: Any]) {
        let sections = (body["state"] as? [String: Any] ?? [:]).filter { SettingsModel.sections.contains($0.key) }
        let found = SettingsModel.problems(sections)
        if !found.isEmpty { return (400, ["problems": found]) }
        saveLock.lock(); defer { saveLock.unlock() }
        do {
            let text = try String(contentsOf: AppSettings.configURL, encoding: .utf8)
            guard body["version"] as? String == Self.version(text) else {
                return (409, ["error": "config.toml changed since this page loaded it. Reload to see the changes."])
            }
            let (newText, changed) = try SettingsModel.apply(text, sections)
            if !changed.isEmpty {
                _ = try TOML.parse(newText)
                let tmp = AppSettings.configURL.appendingPathExtension("tmp")
                try newText.write(to: tmp, atomically: false, encoding: .utf8)
                _ = try FileManager.default.replaceItemAt(AppSettings.configURL, withItemAt: tmp)
                Engine.log("settings page saved: \(changed.joined(separator: ", "))", "settings")
                ConfigStore.shared.reloadNow()
            }
            return (200, ["saved": changed, "applied": !changed.isEmpty, "notes": [String](), "version": Self.version(newText)])
        } catch {
            return (500, ["error": "can't save config.toml: \(error)"])
        }
    }
}
