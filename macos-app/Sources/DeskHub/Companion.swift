import AppKit
import Foundation

/// Runs `python -m deskhub` from the checkout's companion/ folder, keeps it running,
/// and reads its log to know whether the hub is connected.
@MainActor
final class Companion: ObservableObject {
    static let shared = Companion()

    enum State: Equatable {
        case stopped
        case starting
        case searching(String)      // running, hub not reached yet
        case connected(String)      // detail: firmware version
        case failed(String)         // not running, and why

        var title: String {
            switch self {
            case .stopped: return "Durduruldu"
            case .starting: return "Başlıyor…"
            case .searching: return "bağlanıyor…"
            case .connected: return "Ekrana bağlı"
            case .failed: return "Çalışmıyor"
            }
        }

        var detail: String? {
            switch self {
            case .searching(let s), .failed(let s): return s
            case .connected(let fw): return fw.isEmpty ? nil : "Sürüm \(fw)"
            default: return nil
            }
        }

        /// Menu-bar dot: none when all is well.
        var dotColor: NSColor? {
            switch self {
            case .connected: return nil
            case .starting, .searching: return .systemOrange
            case .stopped: return .systemGray
            case .failed: return .systemRed
            }
        }

        var isRunning: Bool {
            switch self {
            case .starting, .searching, .connected: return true
            default: return false
            }
        }
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var lines: [String] = []
    /// The app's own link to the hub (HubBridge).
    @Published var link: HubBridge.Link = .idle
    /// Calendar.app access for the board's calendar (MacCalendar).
    @Published var calendar: MacCalendar.Access = .unknown

    struct Summary: Equatable {
        var title: String
        var detail: String?
        var dot: NSColor?
    }

    /// What the menu shows: the hub link first, then the Python engine behind it.
    var summary: Summary {
        switch link {
        case .connected(let version):
            if case .connected = state { return Summary(title: "Ekrana bağlı", detail: "Sürüm \(version)", dot: nil) }
            let why = state.detail.map { ": \($0)" } ?? ""
            return Summary(title: "Ekrana bağlı", detail: "Python motoru \(state.title.lowercased())\(why)",
                           dot: .systemOrange)
        case .connecting(let host):
            return Summary(title: "Ekran aranıyor…", detail: host, dot: .systemOrange)
        case .refused:
            return Summary(title: "Token yanlış", detail: "Ekran token'ı kabul etmedi. Ayarlar'dan kontrol edin.",
                           dot: .systemRed)
        case .unreachable(let reason):
            return Summary(title: "Ekrana ulaşılamıyor", detail: "\(reason). Yeniden deneniyor.", dot: .systemRed)
        case .idle:
            return Summary(title: state.title, detail: state.detail, dot: state.dotColor)
        }
    }

    private var process: Process?
    private var wantRunning = false
    private var pending = ""
    private var startedAt = Date()
    private var retryDelay: TimeInterval = 2
    private var retryWork: DispatchWorkItem?
    private var alreadyRunning = false
    private static let maxLines = 2000

    // ---- control ----------------------------------------------------------

    func start() {
        wantRunning = true
        retryDelay = 2
        launch()
    }

    func stop() {
        wantRunning = false
        retryWork?.cancel()
        process?.terminate()
        if process == nil { state = .stopped }
    }

    func restart() {
        if let p = process {
            wantRunning = true
            retryDelay = 0.5
            p.terminate()   // exited() starts it again
        } else {
            start()
        }
    }

    /// On quit: SIGTERM, then give it a moment so it lets go of the lock file.
    func stopAndWait() {
        wantRunning = false
        guard let p = process else { return }
        p.terminate()
        let deadline = Date().addingTimeInterval(1.5)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }

    // ---- process ----------------------------------------------------------

    private func launch() {
        guard process == nil else { return }
        retryWork?.cancel()
        let dir = AppSettings.companionDir
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else {
            state = .failed("companion/ klasörü bulunamadı: \(dir.path)")
            return
        }
        guard fm.fileExists(atPath: AppSettings.configURL.path) else {
            state = .failed("config.toml yok. Ayarlar'dan ekran adresini ve token'ı girin.")
            return
        }

        let p = Process()
        let venvPython = dir.appendingPathComponent(".venv/bin/python")
        let args = ["-m", "deskhub", "--config", AppSettings.configURL.path]
        if fm.isExecutableFile(atPath: venvPython.path) {
            // Straight to the venv's python, so SIGTERM reaches the companion itself.
            p.executableURL = venvPython
            p.arguments = args
        } else if let uv = Self.findTool("uv") {
            p.executableURL = URL(fileURLWithPath: uv)
            p.arguments = ["run", "python"] + args
        } else {
            state = .failed("uv bulunamadı. Kurmak için: brew install uv")
            return
        }
        p.currentDirectoryURL = dir
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Self.searchPath.joined(separator: ":")
        env["PYTHONUNBUFFERED"] = "1"
        env["DESKHUB_PARENT_PID"] = String(getpid())   // the companion stops if the app dies
        if let port = HubBridge.shared.startRelay() {
            env["DESKHUB_HUB_HOST"] = "127.0.0.1:\(port)"   // through the app, which holds the hub link
        }
        p.environment = env

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor in self?.ingest(text) }
        }
        p.terminationHandler = { [weak self] proc in
            let code = proc.terminationStatus
            Task { @MainActor in self?.exited(code) }
        }

        alreadyRunning = false
        pending = ""
        append("— başlatılıyor: \(p.executableURL!.lastPathComponent) \(p.arguments!.joined(separator: " "))")
        do {
            try p.run()
            process = p
            startedAt = Date()
            state = .starting
        } catch {
            state = .failed("Başlatılamadı: \(error.localizedDescription)")
        }
    }

    private func exited(_ code: Int32) {
        process = nil
        if !pending.isEmpty { classify(pending); append(pending); pending = "" }
        append("— companion kapandı (çıkış kodu \(code))")
        guard wantRunning else { state = .stopped; return }

        if alreadyRunning {
            state = .failed("Başka bir companion zaten çalışıyor (Terminal veya LaunchAgent). Onu kapatın.")
            schedule(after: 15)
            return
        }
        // A companion that ran a good while and then died starts again quickly.
        if Date().timeIntervalSince(startedAt) > 60 { retryDelay = 2 }
        state = .failed("Kapandı (kod \(code)). \(Int(retryDelay)) sn sonra yeniden denenecek.")
        schedule(after: retryDelay)
        retryDelay = min(retryDelay * 2, 60)
    }

    private func schedule(after seconds: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.wantRunning else { return }
                self.launch()
            }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    // ---- log --------------------------------------------------------------

    private func ingest(_ text: String) {
        pending += text
        var parts = pending.components(separatedBy: "\n")
        pending = parts.removeLast()
        for line in parts where !line.isEmpty {
            classify(line)
            append(line)
        }
    }

    private func append(_ line: String) {
        lines.append(line)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
    }

    /// The companion's log lines that tell the link state (see deskhub/__main__.py).
    private func classify(_ line: String) {
        if let r = line.range(of: "connected to hub") {
            var fw = ""
            if let a = line.range(of: "(firmware ", range: r.upperBound..<line.endIndex),
               let b = line.range(of: ")", range: a.upperBound..<line.endIndex) {
                fw = String(line[a.upperBound..<b.lowerBound])
            }
            state = .connected(fw)
        } else if line.contains("hub not reachable") {
            state = .searching("uygulamaya bağlanıyor")
        } else if line.contains("turned the companion away") {
            state = .searching("Ekran token'ı kabul etmedi. Ayarlar'dan token'ı kontrol edin.")
        } else if line.contains("already running") {
            alreadyRunning = true
        } else if line.contains("config.toml not found") {
            state = .failed("config.toml bulunamadı.")
        }
    }

    func clearLog() { lines.removeAll() }

    /// A line from the app's own (native) features.
    func appendNative(_ line: String) { append(line) }

    // ---- helpers ----------------------------------------------------------

    /// A Finder-launched app gets a bare PATH; add Homebrew's and uv's places
    /// (media-control comes from Homebrew).
    static let searchPath: [String] = {
        let home = NSHomeDirectory()
        var path = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin"]
        for p in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":").map(String.init) where !path.contains(p) {
            path.append(p)
        }
        for p in ["/usr/bin", "/bin", "/usr/sbin", "/sbin"] where !path.contains(p) { path.append(p) }
        return path
    }()

    static func findTool(_ name: String) -> String? {
        searchPath.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}
