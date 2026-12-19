import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var companion: Companion

    @State private var repoPath = AppSettings.repoPath
    @State private var hub = HubConfig.load() ?? HubConfig()
    @State private var autoStart = AppSettings.autoStart
    @State private var launchAtLogin = AppSettings.launchAtLogin
    @State private var legacyAgent = AppSettings.hasLegacyAgent
    @State private var message: String?
    @State private var showToken = false

    var body: some View {
        Form {
            Section("Ekran") {
                Picker("Tür", selection: $hub.kind) {
                    Text("Raspberry Pi").tag("pi")
                    Text("ESP32 (Waveshare)").tag("esp32")
                }
                TextField("Adres", text: $hub.host, prompt: Text("deskhub.local"))
                HStack {
                    if showToken {
                        TextField("Token", text: $hub.token)
                    } else {
                        SecureField("Token", text: $hub.token)
                    }
                    Button { showToken.toggle() } label: {
                        Image(systemName: showToken ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.borderless)
                }
            }

            Section("Companion") {
                HStack {
                    TextField("Proje klasörü", text: $repoPath)
                    Button("Seç…") { chooseFolder() }
                }
                Toggle("Uygulama açılınca companion'ı başlat", isOn: $autoStart)
                Toggle("Oturum açılınca DeskHub'ı aç", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLogin(on) }
                if legacyAgent {
                    HStack {
                        Label("Eski LaunchAgent kurulu; ikinci bir companion başlatır.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Kaldır") {
                            AppSettings.removeLegacyAgent()
                            legacyAgent = AppSettings.hasLegacyAgent
                        }
                    }
                }
            }

            if let message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Kaydet ve yeniden başlat") { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear {
            hub = HubConfig.load() ?? hub
            launchAtLogin = AppSettings.launchAtLogin
            legacyAgent = AppSettings.hasLegacyAgent
        }
    }

    private func save() {
        AppSettings.repoPath = repoPath
        AppSettings.autoStart = autoStart
        let config = AppSettings.configURL
        do {
            if !FileManager.default.fileExists(atPath: config.path) {
                // First run: start from the example so every other section is there.
                let example = AppSettings.companionDir.appendingPathComponent("config.example.toml")
                try FileManager.default.copyItem(at: example, to: config)
            }
            try hub.save(to: config)
            message = "Kaydedildi: \(config.path)"
            HubBridge.shared.reconnectHub()
            companion.restart()
        } catch {
            message = "Kaydedilemedi: \(error.localizedDescription)"
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            try AppSettings.setLaunchAtLogin(on)
            message = nil
        } catch {
            message = "Oturum açılışı ayarlanamadı (uygulama Applications klasöründe olmalı): \(error.localizedDescription)"
        }
        launchAtLogin = AppSettings.launchAtLogin
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: repoPath)
        panel.message = "deskhub-mac-pi klasörünü seçin (içinde companion/ olan)"
        if panel.runModal() == .OK, let url = panel.url { repoPath = url.path }
    }
}
