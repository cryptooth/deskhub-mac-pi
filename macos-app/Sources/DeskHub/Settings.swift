import Foundation
import ServiceManagement

/// App preferences (UserDefaults). The hub address and token live in companion/config.toml.
enum AppSettings {
    private static let d = UserDefaults.standard

    static let defaultRepo = NSHomeDirectory() + "/Documents/Projeler/CLAUDE/SweetDock/deskhub-mac-pi"

    /// The deskhub-mac-pi checkout whose companion/ folder is run.
    static var repoPath: String {
        get { d.string(forKey: "repoPath") ?? defaultRepo }
        set { d.set(newValue, forKey: "repoPath") }
    }

    /// Start the companion when the app opens.
    static var autoStart: Bool {
        get { d.object(forKey: "autoStart") as? Bool ?? true }
        set { d.set(newValue, forKey: "autoStart") }
    }

    static var companionDir: URL { URL(fileURLWithPath: repoPath).appendingPathComponent("companion") }
    static var configURL: URL { companionDir.appendingPathComponent("config.toml") }

    // ---- launch at login (needs the app in /Applications or ~/Applications) ----

    static var launchAtLogin: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static func setLaunchAtLogin(_ on: Bool) throws {
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }

    /// The companion's own LaunchAgent (install_startup.py). With the app in charge it
    /// would start a second companion, so the settings window offers to remove it.
    static let legacyAgent = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/LaunchAgents/com.deskhub.companion.plist")

    static var hasLegacyAgent: Bool { FileManager.default.fileExists(atPath: legacyAgent.path) }

    static func removeLegacyAgent() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["bootout", "gui/\(getuid())", legacyAgent.path]
        try? p.run()
        p.waitUntilExit()
        try? FileManager.default.removeItem(at: legacyAgent)
    }
}

/// The settings page the companion serves on 127.0.0.1 (it advertises port and token here).
enum CompanionSettingsPage {
    static var url: URL? {
        if let u = SettingsServer.shared.url { return u }
        let file = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".deskhub/configurator.json")
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let port = obj["port"] as? Int, let token = obj["token"] as? String
        else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/#t=\(token)")
    }
}
