import AppKit
import SwiftUI

/// The panel under the menu-bar icon.
struct MenuView: View {
    @EnvironmentObject private var companion: Companion
    @EnvironmentObject private var preview: HubPreview
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            screen
            controls
            if companion.calendar == .denied {
                calendarNote
            }
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
        .onAppear { preview.start() }
        .onDisappear { preview.stop() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("DeskHub").font(.headline)
                HStack(spacing: 6) {
                    Circle().fill(Color(nsColor: companion.summary.dot ?? .systemGreen))
                        .frame(width: 8, height: 8)
                    Text(companion.summary.title).font(.subheadline)
                }
                if let detail = companion.summary.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
        }
    }

    /// The hub's screen; click it to tap there.
    private var screen: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.85))
            if let img = preview.image {
                GeometryReader { geo in
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(coordinateSpace: .local) { p in
                            let s = preview.pixelSize
                            preview.tap(at: CGPoint(x: p.x / geo.size.width * s.width,
                                                    y: p.y / geo.size.height * s.height))
                        }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .padding(4)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "display").font(.title2)
                    Text(preview.error ?? "Ekran görüntüsü bekleniyor…").font(.caption)
                }
                .foregroundStyle(.secondary)
            }
        }
        // A fixed size: inside the menu panel an aspect ratio alone lets it shrink to nothing.
        .frame(width: 312, height: 312 * preview.pixelSize.height / max(preview.pixelSize.width, 1))
        .help("Ekranın canlı görüntüsü. Tıkladığınız yere dokunulur.")
    }

    private var controls: some View {
        HStack {
            if companion.state.isRunning {
                Button { companion.stop() } label: { Label("Durdur", systemImage: "stop.fill") }
                Button { companion.restart() } label: { Label("Yeniden başlat", systemImage: "arrow.clockwise") }
            } else {
                Button { companion.start() } label: { Label("Başlat", systemImage: "play.fill") }
                    .keyboardShortcut(.defaultAction)
            }
            Spacer()
        }
        .controlSize(.regular)
    }

    /// Calendar.app access was refused: the board's calendar shows only config.toml feeds.
    private var calendarNote: some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar.badge.exclamationmark").foregroundStyle(.orange)
            Text("Takvim erişimi kapalı, etkinlikler ekranda görünmüyor.").font(.caption)
            Spacer()
            Button("Aç") { MacCalendar.openPrivacySettings() }.controlSize(.small)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            MenuRow(title: "Ayarlar…", symbol: "gearshape") { open("settings") }
            MenuRow(title: "Widget ve sayfa ayarları…", symbol: "slider.horizontal.3") {
                if let url = CompanionSettingsPage.url { NSWorkspace.shared.open(url) }
            }
            .disabled(!companion.state.isRunning || CompanionSettingsPage.url == nil)
            MenuRow(title: "Kayıtlar", symbol: "text.alignleft") { open("logs") }
            MenuRow(title: "DeskHub'dan çık", symbol: "power") { NSApp.terminate(nil) }
        }
    }

    private func open(_ id: String) {
        openWindow(id: id)
        NSApp.activate(ignoringOtherApps: true)
    }
}

/// A full-width, menu-like row.
struct MenuRow: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(title)
                Spacer()
            }
            .padding(.vertical, 5)
            .padding(.horizontal, 6)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(hover && enabled ? Color.accentColor.opacity(0.18) : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
