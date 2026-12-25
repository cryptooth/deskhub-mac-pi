import Foundation
import AppKit

/// Shared pieces of the native companion: config.toml, logging, running tools.
enum Engine {
    /// config.toml, parsed. Re-read when the file changes (the settings page writes it).
    static var config: [String: Any] { ConfigStore.shared.value }

    /// A line in DeskHub's log (Log window).
    static func log(_ msg: String, level: String = "INFO", _ tag: String = "app") {
        let stamp = Self.stampFormat.string(from: Date())
        let line = "\(stamp) \(level) \(tag): \(msg)"
        DispatchQueue.main.async { Companion.shared.appendNative(line) }
        logQueue.async { appendToFile(line) }
    }

    /// ~/.deskhub/deskhub.log, kept under about 1 MB (the previous one is .1).
    static let logFile = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/deskhub.log")
    private static let logQueue = DispatchQueue(label: "deskhub.logfile")

    private static func appendToFile(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let size = (try? fm.attributesOfItem(atPath: logFile.path))?[.size] as? Int, size > 1_000_000 {
            let old = logFile.appendingPathExtension("1")
            try? fm.removeItem(at: old)
            try? fm.moveItem(at: logFile, to: old)
        }
        if !fm.fileExists(atPath: logFile.path) { fm.createFile(atPath: logFile.path, contents: nil) }
        if let h = try? FileHandle(forWritingTo: logFile) {
            h.seekToEndOfFile()
            h.write(Data((line + "\n").utf8))
            try? h.close()
        }
    }

    private static let stampFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss,SSS"
        return f
    }()

    /// Run a program and return its standard output (nil if it could not start or timed out).
    @discardableResult
    static func run(_ path: String, _ args: [String], timeout: TimeInterval = 5, input: Data? = nil) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let inPipe = input != nil ? Pipe() : nil
        p.standardInput = inPipe ?? FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        if let input, let inPipe {
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
        }
        // Read while it runs, so a large output does not block the pipe.
        var data = Data()
        let reader = DispatchQueue(label: "deskhub.run")
        let done = DispatchSemaphore(value: 0)
        reader.async {
            data = out.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            return nil
        }
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    /// Run AppleScript inside DeskHub instead of starting /usr/bin/osascript.
    ///
    /// Each osascript launch registers with WindowServer as a new app. Polling it every second
    /// (now playing, mute tile states) piled up ~300,000 launches in two days and is the prime
    /// suspect for the WindowServer crashes that logged the user out. Scripts are compiled once
    /// and run on the main thread, where NSAppleScript belongs. Returns nil on error.
    @discardableResult
    static func appleScript(_ source: String) -> String? {
        let work = { () -> String? in
            let script: NSAppleScript
            if let s = scriptCache[source] {
                script = s
            } else {
                // It now runs on the main thread: a hung app must not freeze DeskHub for the
                // default two-minute Apple event timeout.
                let text = source.contains("on run") ? source : "with timeout of 3 seconds\n\(source)\nend timeout"
                guard let s = NSAppleScript(source: text) else { return nil }
                var err: NSDictionary?
                if !s.compileAndReturnError(&err) { return nil }
                if scriptCache.count > 64 { scriptCache.removeAll() }
                scriptCache[source] = s
                script = s
            }
            var err: NSDictionary?
            let out = script.executeAndReturnError(&err)
            if err != nil { return nil }
            // osascript printed booleans and numbers as text; keep callers' "true"/"42" checks working.
            switch out.descriptorType {
            case typeTrue: return "true"
            case typeFalse: return "false"
            case typeBoolean: return out.booleanValue ? "true" : "false"
            case typeSInt16, typeSInt32, typeSInt64: return String(out.int32Value)
            default: return out.stringValue ?? ""
            }
        }
        if Thread.isMainThread { return work() }
        // Not main.sync: the main thread can be waiting on one of our queues (system sleep
        // handler), which would deadlock. Give up after 4 s like the old osascript timeout.
        let box = ScriptResult()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.main.async { box.value = work(); done.signal() }
        return done.wait(timeout: .now() + 4) == .timedOut ? nil : box.value
    }

    private final class ScriptResult: @unchecked Sendable { var value: String? }

    /// Compiled scripts, touched only on the main thread.
    private static var scriptCache: [String: NSAppleScript] = [:]

    /// True when an app with this bundle id is running (no process launch needed).
    static func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Start a program and leave it running (for tiles and launches).
    static func spawn(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { log("could not start \(path): \(error.localizedDescription)", level: "WARNING") }
    }

    /// Where Homebrew puts a tool (GUI apps don't get the shell's PATH).
    static func which(_ name: String) -> String? {
        for dir in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin"] {
            let p = dir + "/" + name
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    /// The hub's fonts are ASCII: fold accents and typographic marks, collapse spaces.
    static func ascii(_ s: String?, _ limit: Int = 120) -> String {
        guard var s, !s.isEmpty else { return "" }
        for (a, b) in [("‘", "'"), ("’", "'"), ("“", "\""), ("”", "\""), ("–", "-"), ("—", "-"), ("…", "..."),
                       ("·", "-"), ("•", "-"), ("ı", "i"), ("ß", "ss"), ("æ", "ae"), ("Æ", "AE"), ("ø", "o"),
                       ("Ø", "O"), ("ł", "l"), ("Ł", "L"), ("đ", "d"), ("Đ", "D")] {
            s = s.replacingOccurrences(of: a, with: b)
        }
        let folded = s.applyingTransform(.toLatin, reverse: false) ?? s
        let plain = folded.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        let kept = String(String.UnicodeScalarView(plain.unicodeScalars.filter { $0.isASCII && ($0.value >= 32 || $0 == "\n") }))
        let collapsed = kept.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).joined(separator: " ")
        return String(collapsed.prefix(limit))
    }
}

/// config.toml, watched for changes.
final class ConfigStore: @unchecked Sendable {
    static let shared = ConfigStore()

    private let lock = NSLock()
    private var cached: [String: Any] = [:]
    private var stamp: Date?
    private var listeners: [([String: Any], [String: Any]) -> Void] = []
    private var timer: DispatchSourceTimer?

    var value: [String: Any] {
        lock.lock(); defer { lock.unlock() }
        if stamp == nil { reloadLocked() }
        return cached
    }

    /// Called (on a background queue) with the new and old config after the file changes.
    func onChange(_ f: @escaping ([String: Any], [String: Any]) -> Void) {
        lock.lock(); listeners.append(f); lock.unlock()
        startWatching()
    }

    private func startWatching() {
        lock.lock(); defer { lock.unlock() }
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "deskhub.config"))
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    private func modDate() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: AppSettings.configURL.path))?[.modificationDate] as? Date
    }

    /// Pick up a change made by the app itself right away.
    func reloadNow() { check() }

    private func check() {
        lock.lock()
        guard let m = modDate(), m != stamp else { lock.unlock(); return }
        let old = cached
        reloadLocked()
        let new = cached, ls = listeners
        lock.unlock()
        ls.forEach { $0(new, old) }
    }

    private func reloadLocked() {
        stamp = modDate() ?? Date.distantPast
        guard let text = try? String(contentsOf: AppSettings.configURL, encoding: .utf8) else { return }
        do {
            cached = try TOML.parse(text)
        } catch {
            Engine.log("\(error)", level: "WARNING", "config")
        }
    }
}
