import AppKit
import Foundation

/// What the menu shows: the hub link, Calendar access, and the app's log.
/// (Everything the Python companion did now runs in the app itself.)
@MainActor
final class Companion: ObservableObject {
    static let shared = Companion()

    @Published private(set) var lines: [String] = []
    /// The app's link to the hub (HubBridge).
    @Published var link: HubBridge.Link = .idle
    /// Calendar.app access for the board's calendar (MacCalendar).
    @Published var calendar: MacCalendar.Access = .unknown

    struct Summary: Equatable {
        var title: String
        var detail: String?
        var dot: NSColor?
    }

    var summary: Summary {
        switch link {
        case .connected(let version):
            return Summary(title: "Connected to the screen", detail: "Version \(version)", dot: nil)
        case .connecting(let host):
            return Summary(title: "Looking for the screen…", detail: host, dot: .systemOrange)
        case .refused:
            return Summary(title: "Wrong token", detail: "The screen didn't accept the token. Check it in Settings.",
                           dot: .systemRed)
        case .unreachable(let reason):
            return Summary(title: "Can't reach the screen", detail: "\(reason). Trying again.", dot: .systemRed)
        case .idle:
            return Summary(title: "Starting…", detail: nil, dot: .systemGray)
        }
    }

    private static let maxLines = 2000

    func reconnect() { HubBridge.shared.reconnectHub() }

    func clearLog() { lines.removeAll() }

    /// A line from one of the app's features (Engine.log).
    func appendNative(_ line: String) {
        lines.append(line)
        if lines.count > Self.maxLines { lines.removeFirst(lines.count - Self.maxLines) }
    }

    /// A Finder-launched app gets a bare PATH; add Homebrew's places (media-control,
    /// claude, agy come from there).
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
