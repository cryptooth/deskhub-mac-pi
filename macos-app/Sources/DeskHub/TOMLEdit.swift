import Foundation

/// Edits config.toml in place, line by line, so comments and layout survive (the job
/// tomlkit did for the settings page). Only the keys and blocks it is told to change
/// are rewritten. Values are written from Swift values: String, Int, Double, Bool,
/// [Any], and TOMLEdit.Row (an ordered table) for inline tables and [[blocks]].
struct TOMLEdit {
    typealias Row = [(String, Any)]
    var lines: [String]

    init(_ text: String) {
        var l = text.components(separatedBy: "\n")
        if l.last == "" { l.removeLast() }
        lines = l
    }

    var text: String { lines.joined(separator: "\n") + "\n" }

    // MARK: structure

    struct Section {
        var name: String          // "" for the top of the file
        var aot: Bool             // [[name]]
        var header: Int           // line index, -1 for the top
        var keys: [(key: String, start: Int, end: Int)] = []
        var lastContent: Int      // last line that holds a key (or the header)
    }

    /// Bracket depth change of a value's text, ignoring strings and comments.
    static func depth(_ s: Substring, inString: inout String?) -> Int {
        var d = 0
        var i = s.startIndex
        while i < s.endIndex {
            let ch = s[i]
            if let q = inString {
                if s[i...].hasPrefix(q) && (q.count == 3 || ch != "\\") {
                    inString = nil; i = s.index(i, offsetBy: q.count); continue
                }
                if ch == "\\" && q.hasPrefix("\"") { i = s.index(after: i); if i < s.endIndex { i = s.index(after: i) }; continue }
                i = s.index(after: i); continue
            }
            if ch == "#" { break }
            if s[i...].hasPrefix("\"\"\"") || s[i...].hasPrefix("'''") { inString = String(s[i...].prefix(3)); i = s.index(i, offsetBy: 3); continue }
            if ch == "\"" || ch == "'" { inString = String(ch) } else if ch == "[" || ch == "{" { d += 1 } else if ch == "]" || ch == "}" { d -= 1 }
            i = s.index(after: i)
        }
        // A single-line string never runs to the next line.
        if let q = inString, q.count == 1 { inString = nil }
        return d
    }

    static func headerName(_ t: String) -> (String, Bool)? {
        guard t.hasPrefix("[") else { return nil }
        let aot = t.hasPrefix("[[")
        let open = aot ? 2 : 1
        guard let close = t.range(of: aot ? "]]" : "]") else { return nil }
        let inner = t[t.index(t.startIndex, offsetBy: open)..<close.lowerBound]
        let parts = inner.split(separator: ".").map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        return (parts.joined(separator: "."), aot)
    }

    func sections() -> [Section] {
        var out = [Section(name: "", aot: false, header: -1, lastContent: -1)]
        var i = 0
        while i < lines.count {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.isEmpty || t.hasPrefix("#") { i += 1; continue }
            if let (name, aot) = Self.headerName(t) {
                out.append(Section(name: name, aot: aot, header: i, lastContent: i)); i += 1; continue
            }
            guard let eq = t.firstIndex(of: "=") else { i += 1; continue }
            let key = t[..<eq].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            var inStr: String?
            var d = Self.depth(t[t.index(after: eq)...], inString: &inStr)
            let start = i
            while (d > 0 || inStr != nil) && i + 1 < lines.count {
                i += 1
                d += Self.depth(Substring(lines[i]), inString: &inStr)
            }
            out[out.count - 1].keys.append((key, start, i))
            out[out.count - 1].lastContent = i
            i += 1
        }
        return out
    }

    /// Where a section's block ends: the next header, less the comments and blank
    /// lines just above it (they belong to the next block).
    private func blockEnd(_ secs: [Section], _ idx: Int) -> Int {
        let next = idx + 1 < secs.count ? secs[idx + 1].header : lines.count
        return max(secs[idx].lastContent, min(next - 1, secs[idx].lastContent))
    }

    // MARK: values

    static func quote(_ s: String) -> String {
        var o = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": o += "\\\""
            case "\\": o += "\\\\"
            case "\n": o += "\\n"
            case "\t": o += "\\t"
            case "\r": o += "\\r"
            default:
                if u.value < 0x20 || u.value == 0x7f { o += String(format: "\\u%04X", u.value) } else { o.unicodeScalars.append(u) }
            }
        }
        return o + "\""
    }

    static func key(_ k: String) -> String {
        k.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil ? k : quote(k)
    }

    static func value(_ v: Any, multiline: Bool = false) -> String {
        if let n = v as? NSNumber, !(v is String) {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            if !CFNumberIsFloatType(n) { return String(n.int64Value) }
            let d = n.doubleValue
            return d == d.rounded() && abs(d) < 1e15 ? String(format: "%.1f", d) : String(d)
        }
        switch v {
        case let b as Bool: return b ? "true" : "false"
        case let s as String: return quote(s)
        case let i as Int: return String(i)
        case let d as Double: return d == d.rounded() && abs(d) < 1e15 ? String(format: "%.1f", d) : String(d)
        case let r as Row: return "{" + r.map { "\(key($0.0)) = \(value($0.1))" }.joined(separator: ", ") + "}"
        case let a as [Any]:
            if multiline && !a.isEmpty { return "[\n" + a.map { "    " + value($0) + ",\n" }.joined() + "]" }
            return "[" + a.map { value($0) }.joined(separator: ", ") + "]"
        case let n as NSNumber: return CFNumberIsFloatType(n) ? value(n.doubleValue) : String(n.intValue)
        default: return quote(String(describing: v))
        }
    }

    // MARK: edits

    private func find(_ table: String) -> Int? {
        sections().firstIndex { $0.name == table && !$0.aot && ($0.header >= 0 || table.isEmpty) }
    }

    /// Set `table.key` (table "" = top of the file). An existing line is replaced in
    /// place, keeping a trailing comment; a new key goes after the table's last key.
    mutating func set(_ table: String, _ k: String, _ v: Any, multiline: Bool = false) {
        let text = "\(Self.key(k)) = \(Self.value(v, multiline: multiline))"
        let secs = sections()
        if let si = find(table), let e = secs[si].keys.first(where: { $0.key == k }) {
            var comment = ""
            if e.start == e.end, let c = trailingComment(lines[e.start]) { comment = "  " + c }
            let indent = String(lines[e.start].prefix { $0 == " " || $0 == "\t" })
            lines.replaceSubrange(e.start...e.end, with: (indent + text + comment).components(separatedBy: "\n"))
            return
        }
        if let si = find(table) {
            lines.insert(contentsOf: text.components(separatedBy: "\n"), at: secs[si].lastContent + 1)
            return
        }
        if table.isEmpty {
            // Before the first header.
            let at = secs.count > 1 ? secs[1].header : lines.count
            lines.insert(contentsOf: text.components(separatedBy: "\n"), at: at)
            return
        }
        if lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { lines.append("") }
        lines.append("[\(table)]")
        lines.append(contentsOf: text.components(separatedBy: "\n"))
    }

    mutating func remove(_ table: String, _ k: String) {
        let secs = sections()
        guard let si = find(table), let e = secs[si].keys.first(where: { $0.key == k }) else { return }
        lines.removeSubrange(e.start...e.end)
    }

    func has(_ table: String, _ k: String) -> Bool {
        guard let si = find(table) else { return false }
        return sections()[si].keys.contains { $0.key == k }
    }

    private func trailingComment(_ line: String) -> String? {
        var inStr: Character?
        var prev: Character = " "
        for (i, ch) in zip(line.indices, line) {
            if let q = inStr { if ch == q && !(q == "\"" && prev == "\\") { inStr = nil } }
            else if ch == "\"" || ch == "'" { inStr = ch }
            else if ch == "#" { return String(line[i...]) }
            prev = ch
        }
        return nil
    }

    private func block(_ row: Row, _ name: String) -> [String] {
        ["[[\(name)]]"] + row.map { "\(Self.key($0.0)) = \(Self.value($0.1))" }
    }

    /// Indexes into sections() of the [[name]] blocks.
    private func blocks(_ name: String) -> [Int] {
        sections().enumerated().filter { $0.element.name == name && $0.element.aot }.map { $0.offset }
    }

    func count(_ name: String) -> Int { blocks(name).count }

    /// Add a [[name]] block after the last one (or at the end of the file).
    mutating func append(_ name: String, _ row: Row) {
        // An empty inline `name = []` can't sit next to [[name]] blocks.
        let parts = name.split(separator: ".").map(String.init)
        let parent = parts.dropLast().joined(separator: ".")
        if let si = find(parent), let e = sections()[si].keys.first(where: { $0.key == parts.last! }) {
            let v = lines[e.start...e.end].joined().replacingOccurrences(of: " ", with: "")
            if v.hasSuffix("=[]") { lines.removeSubrange(e.start...e.end) }
        }
        let secs = sections()
        let b = blocks(name)
        if let last = b.last {
            lines.insert(contentsOf: [""] + block(row, name), at: blockEnd(secs, last) + 1)
        } else {
            if lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { lines.append("") }
            lines.append(contentsOf: block(row, name))
        }
    }

    /// Delete the index-th [[name]] block (with the blank line after it).
    mutating func removeBlock(_ name: String, _ index: Int) {
        let secs = sections()
        let b = blocks(name)
        guard index < b.count else { return }
        let s = secs[b[index]]
        var end = blockEnd(secs, b[index])
        var start = s.header
        if end + 1 < lines.count && lines[end + 1].trimmingCharacters(in: .whitespaces).isEmpty { end += 1 }
        else if end + 1 >= lines.count {
            // The last block: take the blank line above it instead.
            while start > 0 && lines[start - 1].trimmingCharacters(in: .whitespaces).isEmpty { start -= 1 }
        }
        lines.removeSubrange(start...end)
    }

    /// Set a key inside the index-th [[name]] block.
    mutating func setInBlock(_ name: String, _ index: Int, _ k: String, _ v: Any) {
        let secs = sections()
        let b = blocks(name)
        guard index < b.count else { return }
        let s = secs[b[index]]
        let text = "\(Self.key(k)) = \(Self.value(v))"
        if let e = s.keys.first(where: { $0.key == k }) { lines.replaceSubrange(e.start...e.end, with: [text]) }
        else { lines.insert(text, at: s.lastContent + 1) }
    }

    /// Replace every [[name]] block with these rows, where the first one was.
    mutating func replaceBlocks(_ name: String, _ rows: [Row]) {
        var at: Int?
        while let first = blocks(name).first {
            at = at ?? sections()[first].header
            removeBlock(name, 0)
        }
        // A legacy inline array (`shortcuts = [...]`) goes too.
        if find("") != nil, has("", name) { remove("", name) }
        var new: [String] = []
        for (i, r) in rows.enumerated() { new += (i > 0 ? [""] : []) + block(r, name) }
        if var a = at {
            a = min(a, lines.count)
            if a < lines.count && !new.isEmpty { new.append("") }
            lines.insert(contentsOf: new, at: a)
        } else if !new.isEmpty {
            if lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == false { lines.append("") }
            lines.append(contentsOf: new)
        }
    }
}
