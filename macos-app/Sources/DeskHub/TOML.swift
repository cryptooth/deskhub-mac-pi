import Foundation

/// A small TOML reader for config.toml: tables, arrays of tables, dotted keys,
/// strings (basic, literal, multi-line), integers, floats, booleans, arrays and
/// inline tables. Dates are kept as strings. Values come back as Swift types:
/// String, Int, Double, Bool, [Any], [String: Any].
enum TOML {
    struct ParseError: Error, CustomStringConvertible {
        let line: Int
        let message: String
        var description: String { "config.toml line \(line): \(message)" }
    }

    static func parse(_ text: String) throws -> [String: Any] {
        var p = Parser(Array(text.unicodeScalars))
        return try p.document()
    }

    private struct Parser {
        let s: [Unicode.Scalar]
        var i = 0
        var line = 1
        var root: [String: Any] = [:]
        var current: [String] = []            // path of the table being filled
        var currentIsArrayItem = false

        init(_ s: [Unicode.Scalar]) { self.s = s }

        var atEnd: Bool { i >= s.count }
        var c: Unicode.Scalar { s[i] }

        func fail(_ m: String) -> ParseError { ParseError(line: line, message: m) }

        mutating func advance() { if s[i] == "\n" { line += 1 }; i += 1 }

        mutating func skipSpaces() { while !atEnd && (c == " " || c == "\t") { i += 1 } }

        mutating func skipComment() {
            if !atEnd && c == "#" { while !atEnd && c != "\n" { i += 1 } }
        }

        /// Spaces, comments and newlines (inside arrays).
        mutating func skipAll() {
            while !atEnd {
                if c == " " || c == "\t" || c == "\r" || c == "\n" { advance() }
                else if c == "#" { skipComment() }
                else { break }
            }
        }

        mutating func endOfLine() throws {
            skipSpaces(); skipComment()
            if atEnd { return }
            if c == "\r" { i += 1 }
            guard !atEnd, c == "\n" else { throw fail("unexpected text after a value") }
            advance()
        }

        mutating func document() throws -> [String: Any] {
            while true {
                skipAll()
                if atEnd { break }
                if c == "[" {
                    try header()
                } else {
                    let key = try keyPath()
                    skipSpaces()
                    guard !atEnd, c == "=" else { throw fail("expected =") }
                    i += 1
                    skipSpaces()
                    let v = try value()
                    try set(path: current + key, value: v, arrayItem: currentIsArrayItem, base: current.count)
                    try endOfLine()
                }
            }
            return root
        }

        mutating func header() throws {
            i += 1
            let array = !atEnd && c == "["
            if array { i += 1 }
            skipSpaces()
            let path = try keyPath()
            skipSpaces()
            guard !atEnd, c == "]" else { throw fail("expected ]") }
            i += 1
            if array {
                guard !atEnd, c == "]" else { throw fail("expected ]]") }
                i += 1
            }
            try endOfLine()
            current = path
            currentIsArrayItem = array
            if array {
                appendTable(path)
            } else {
                ensureTable(path)
            }
        }

        mutating func keyPath() throws -> [String] {
            var parts: [String] = []
            while true {
                skipSpaces()
                guard !atEnd else { throw fail("expected a key") }
                if c == "\"" { parts.append(try basicString()) }
                else if c == "'" { parts.append(try literalString()) }
                else {
                    var k = ""
                    while !atEnd, c.properties.isAlphabetic || ("0"..."9").contains(c) || c == "_" || c == "-" {
                        k.unicodeScalars.append(c); i += 1
                    }
                    guard !k.isEmpty else { throw fail("bad key") }
                    parts.append(k)
                }
                skipSpaces()
                if !atEnd && c == "." { i += 1; continue }
                return parts
            }
        }

        // ---- values --------------------------------------------------------

        mutating func value() throws -> Any {
            guard !atEnd else { throw fail("missing value") }
            switch c {
            case "\"":
                if lookingAt("\"\"\"") { return try multiBasic() }
                return try basicString()
            case "'":
                if lookingAt("'''") { return try multiLiteral() }
                return try literalString()
            case "[": return try array()
            case "{": return try inlineTable()
            case "t", "f":
                if lookingAt("true") { i += 4; return true }
                if lookingAt("false") { i += 5; return false }
                throw fail("bad value")
            default: return try number()
            }
        }

        func lookingAt(_ t: String) -> Bool {
            let u = Array(t.unicodeScalars)
            guard i + u.count <= s.count else { return false }
            return Array(s[i..<i + u.count]) == u
        }

        mutating func escape(into out: inout String) throws {
            i += 1
            guard !atEnd else { throw fail("bad escape") }
            let e = c
            i += 1
            switch e {
            case "n": out += "\n"
            case "t": out += "\t"
            case "r": out += "\r"
            case "b": out += "\u{8}"
            case "f": out += "\u{c}"
            case "\"": out += "\""
            case "\\": out += "\\"
            case "u", "U":
                let n = e == "u" ? 4 : 8
                guard i + n <= s.count, let v = UInt32(String(String.UnicodeScalarView(s[i..<i + n])), radix: 16),
                      let u = Unicode.Scalar(v) else { throw fail("bad unicode escape") }
                out.unicodeScalars.append(u)
                i += n
            default: throw fail("bad escape \\\(e)")
            }
        }

        mutating func basicString() throws -> String {
            i += 1
            var out = ""
            while true {
                guard !atEnd, c != "\n" else { throw fail("unterminated string") }
                if c == "\"" { i += 1; return out }
                if c == "\\" { try escape(into: &out); continue }
                out.unicodeScalars.append(c); i += 1
            }
        }

        mutating func literalString() throws -> String {
            i += 1
            var out = ""
            while true {
                guard !atEnd, c != "\n" else { throw fail("unterminated string") }
                if c == "'" { i += 1; return out }
                out.unicodeScalars.append(c); i += 1
            }
        }

        mutating func multiBasic() throws -> String {
            i += 3
            if lookingAt("\r\n") { i += 2; line += 1 } else if !atEnd && c == "\n" { advance() }
            var out = ""
            while true {
                guard !atEnd else { throw fail("unterminated string") }
                if lookingAt("\"\"\"") {
                    i += 3
                    while !atEnd && c == "\"" { out += "\""; i += 1 }   // up to two quotes before the end
                    return out
                }
                if c == "\\" {
                    // A backslash at the end of a line trims the line break and leading space.
                    var j = i + 1
                    while j < s.count && (s[j] == " " || s[j] == "\t" || s[j] == "\r") { j += 1 }
                    if j < s.count && s[j] == "\n" {
                        i = j
                        while !atEnd && (c == " " || c == "\t" || c == "\n" || c == "\r") { advance() }
                        continue
                    }
                    try escape(into: &out); continue
                }
                out.unicodeScalars.append(c); advance()
            }
        }

        mutating func multiLiteral() throws -> String {
            i += 3
            if lookingAt("\r\n") { i += 2; line += 1 } else if !atEnd && c == "\n" { advance() }
            var out = ""
            while true {
                guard !atEnd else { throw fail("unterminated string") }
                if lookingAt("'''") {
                    i += 3
                    while !atEnd && c == "'" { out += "'"; i += 1 }
                    return out
                }
                out.unicodeScalars.append(c); advance()
            }
        }

        mutating func number() throws -> Any {
            var t = ""
            while !atEnd, !" \t\r\n,]}#".unicodeScalars.contains(c) { t.unicodeScalars.append(c); i += 1 }
            let clean = t.replacingOccurrences(of: "_", with: "")
            if clean == "inf" || clean == "+inf" { return Double.infinity }
            if clean == "-inf" { return -Double.infinity }
            if clean.hasSuffix("nan") { return Double.nan }
            if clean.hasPrefix("0x"), let v = Int(clean.dropFirst(2), radix: 16) { return v }
            if clean.hasPrefix("0o"), let v = Int(clean.dropFirst(2), radix: 8) { return v }
            if clean.hasPrefix("0b"), let v = Int(clean.dropFirst(2), radix: 2) { return v }
            if let v = Int(clean) { return v }
            if let v = Double(clean) { return v }
            // Dates and times: kept as text.
            if clean.first?.isNumber == true { return t }
            throw fail("bad value \(t)")
        }

        mutating func array() throws -> [Any] {
            i += 1
            var out: [Any] = []
            while true {
                skipAll()
                guard !atEnd else { throw fail("unterminated array") }
                if c == "]" { i += 1; return out }
                out.append(try value())
                skipAll()
                guard !atEnd else { throw fail("unterminated array") }
                if c == "," { i += 1; continue }
                if c == "]" { i += 1; return out }
                throw fail("expected , or ] in an array")
            }
        }

        mutating func inlineTable() throws -> [String: Any] {
            i += 1
            var t: [String: Any] = [:]
            skipSpaces()
            if !atEnd && c == "}" { i += 1; return t }
            while true {
                let key = try keyPath()
                skipSpaces()
                guard !atEnd, c == "=" else { throw fail("expected = in an inline table") }
                i += 1
                skipSpaces()
                let v = try value()
                Self.put(&t, key, v)
                skipSpaces()
                guard !atEnd else { throw fail("unterminated inline table") }
                if c == "," { i += 1; skipSpaces(); continue }
                if c == "}" { i += 1; return t }
                throw fail("expected , or } in an inline table")
            }
        }

        static func put(_ t: inout [String: Any], _ path: [String], _ v: Any) {
            if path.count == 1 { t[path[0]] = v; return }
            var sub = t[path[0]] as? [String: Any] ?? [:]
            put(&sub, Array(path.dropFirst()), v)
            t[path[0]] = sub
        }

        // ---- building the tree ----------------------------------------------

        mutating func ensureTable(_ path: [String]) {
            root = Self.withTable(root, path[...]) { $0 }
        }

        mutating func appendTable(_ path: [String]) {
            let parent = Array(path.dropLast()), last = path.last!
            root = Self.withTable(root, parent[...]) { t in
                var t = t
                var arr = t[last] as? [Any] ?? []
                arr.append([String: Any]())
                t[last] = arr
                return t
            }
        }

        /// Rebuild `t` with `f` applied to the table at `path` (the last item of an
        /// array of tables, as TOML means).
        static func withTable(_ t: [String: Any], _ path: ArraySlice<String>,
                              _ f: ([String: Any]) -> [String: Any]) -> [String: Any] {
            guard let k = path.first else { return f(t) }
            var t = t
            if var arr = t[k] as? [Any], let lastT = arr.last as? [String: Any] {
                arr[arr.count - 1] = withTable(lastT, path.dropFirst(), f)
                t[k] = arr
            } else {
                t[k] = withTable(t[k] as? [String: Any] ?? [:], path.dropFirst(), f)
            }
            return t
        }

        mutating func set(path: [String], value: Any, arrayItem: Bool, base: Int) throws {
            let table = Array(path.dropLast()), key = path.last!
            root = Self.withTable(root, table[...]) { t in
                var t = t
                t[key] = value
                return t
            }
        }
    }
}

/// Typed reads from a parsed TOML table.
extension Dictionary where Key == String, Value == Any {
    func table(_ k: String) -> [String: Any] { self[k] as? [String: Any] ?? [:] }
    func tables(_ k: String) -> [[String: Any]] { (self[k] as? [Any])?.compactMap { $0 as? [String: Any] } ?? [] }
    func str(_ k: String, _ d: String = "") -> String {
        if let s = self[k] as? String { return s }
        if let n = self[k] as? Int { return String(n) }
        if let n = self[k] as? Double { return String(n) }
        return d
    }
    func int(_ k: String, _ d: Int = 0) -> Int {
        if let n = self[k] as? Int { return n }
        if let n = self[k] as? Double { return Int(n) }
        if let s = self[k] as? String, let n = Int(s) { return n }
        return d
    }
    func double(_ k: String, _ d: Double = 0) -> Double {
        if let n = self[k] as? Double { return n }
        if let n = self[k] as? Int { return Double(n) }
        if let s = self[k] as? String, let n = Double(s) { return n }
        return d
    }
    func bool(_ k: String, _ d: Bool = false) -> Bool { self[k] as? Bool ?? d }
    func strings(_ k: String) -> [String] { (self[k] as? [Any])?.compactMap { $0 as? String } ?? [] }
}
