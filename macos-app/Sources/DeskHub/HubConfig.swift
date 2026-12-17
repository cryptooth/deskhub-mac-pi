import Foundation

/// The [hub] table of companion/config.toml: only the keys this app edits.
/// The rest of the file is left exactly as it is (comments included).
struct HubConfig: Equatable {
    var kind = "pi"
    var host = "deskhub.local"
    var token = ""

    static func load(from url: URL = AppSettings.configURL) -> HubConfig? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var cfg = HubConfig()
        var inHub = false
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inHub = (line == "[hub]"); continue }
            guard inHub, let (key, value) = parse(line) else { continue }
            switch key {
            case "kind": cfg.kind = value
            case "host": cfg.host = value
            case "token": cfg.token = value
            default: break
            }
        }
        return cfg
    }

    /// Write host, token and kind into [hub], replacing existing lines or adding them.
    func save(to url: URL = AppSettings.configURL) throws {
        var lines = ((try? String(contentsOf: url, encoding: .utf8)) ?? "").components(separatedBy: "\n")
        let values = ["kind": kind, "host": host, "token": token]
        var done = Set<String>()
        var hubStart: Int?
        var hubEnd = lines.count
        for (i, raw) in lines.enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                if hubStart != nil && hubEnd == lines.count { hubEnd = i }
                if line == "[hub]" { hubStart = i; hubEnd = lines.count }
                continue
            }
            guard let start = hubStart, i > start, hubEnd == lines.count,
                  let (key, _) = Self.parse(line), let v = values[key] else { continue }
            lines[i] = "\(key) = \(Self.quote(v))"
            done.insert(key)
        }
        let missing = ["kind", "host", "token"].filter { !done.contains($0) }.map { "\($0) = \(Self.quote(values[$0]!))" }
        if let start = hubStart {
            // After the last non-blank line of the table.
            var at = hubEnd
            while at > start + 1 && lines[at - 1].trimmingCharacters(in: .whitespaces).isEmpty { at -= 1 }
            lines.insert(contentsOf: missing, at: at)
        } else {
            lines.insert(contentsOf: ["[hub]"] + missing + [""], at: 0)
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    /// `key = "value"` (or a bare value), ignoring comments. Nil for anything else.
    private static func parse(_ line: String) -> (String, String)? {
        guard !line.hasPrefix("#"), let eq = line.firstIndex(of: "=") else { return nil }
        let key = line[..<eq].trimmingCharacters(in: .whitespaces)
        var rest = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("\"") {
            var out = ""
            var escaped = false
            for ch in rest.dropFirst() {
                if escaped { out.append(ch); escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == "\"" { break }
                else { out.append(ch) }
            }
            return (key, out)
        }
        if let hash = rest.firstIndex(of: "#") { rest = String(rest[..<hash]) }
        return (key, rest.trimmingCharacters(in: .whitespaces))
    }

    private static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// http://host[:port] for the hub's debug endpoints.
    var baseURL: URL? { URL(string: "http://\(host)") }
}
