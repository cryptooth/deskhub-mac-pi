import AppKit
import SwiftUI

@main
struct DeskHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var companion = Companion.shared
    @StateObject private var preview = HubPreview()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(companion)
                .environmentObject(preview)
        } label: {
            MenuBarLabel(summary: companion.summary)
        }
        .menuBarExtraStyle(.window)

        Window("DeskHub Ayarları", id: "settings") {
            SettingsView()
                .environmentObject(companion)
        }
        .windowResizability(.contentSize)

        Window("DeskHub Kayıtları", id: "logs") {
            LogView()
                .environmentObject(companion)
        }
        .defaultSize(width: 760, height: 460)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // One DeskHub at a time: a second copy (e.g. opened from build/ or Spotlight)
        // would only find the companion taken. Leave the running one in charge.
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        if !others.isEmpty {
            NSApp.terminate(nil)
            return
        }
        Task { @MainActor in
            // The app holds the hub link itself; Python reaches the hub through it.
            HubBridge.shared.onLink = { link in Companion.shared.link = link }
            _ = HubBridge.shared.startRelay()
            HubBridge.shared.connectHub()
            MacStats.shared.start()
            MacCalendar.shared.onAccess = { Companion.shared.calendar = $0 }
            MacCalendar.shared.start()
            MacMedia.shared.start()
            Board.shared.start()
            AIUsage.shared.start()
            Printers.shared.start()
            NetStats.shared.start()
            GitHubContrib.shared.start()
            Games.shared.start()
            if AppSettings.autoStart { Companion.shared.start() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { Companion.shared.stopAndWait() }
    }
}

/// The menu-bar icon: the monitor template image, with a small dot for the link state.
struct MenuBarLabel: View {
    let summary: Companion.Summary

    var body: some View {
        let base = Self.icon
        Image(nsImage: Self.badged(base, color: summary.dot))
            .accessibilityLabel("DeskHub: \(summary.title)")
    }

    static let icon: NSImage = {
        if let url = Bundle.main.url(forResource: "MenuBarIconTemplate", withExtension: "png"),
           let img = NSImage(contentsOf: url) {
            img.size = NSSize(width: 18, height: 18)
            img.isTemplate = true
            return img
        }
        let img = NSImage(systemSymbolName: "display", accessibilityDescription: "DeskHub")!
        img.isTemplate = true
        return img
    }()

    /// Template icon as-is while connected; otherwise a coloured dot in the corner
    /// (the result is no longer a template, so draw the monitor in the menu bar's text colour).
    static func badged(_ base: NSImage, color: NSColor?) -> NSImage {
        guard let color else { return base }
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let tint = NSColor.labelColor
            let mono = base.copy() as! NSImage
            mono.lockFocus()
            tint.set()
            NSRect(origin: .zero, size: mono.size).fill(using: .sourceAtop)
            mono.unlockFocus()
            mono.draw(in: rect)
            let d: CGFloat = 7
            let dot = NSRect(x: rect.maxX - d, y: 0, width: d, height: d)
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: dot.insetBy(dx: -1, dy: -1)).fill()
            color.setFill()
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        img.isTemplate = false
        return img
    }
}
