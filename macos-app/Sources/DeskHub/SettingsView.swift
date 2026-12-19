import AppKit
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var companion: Companion

    @State private var repoPath = AppSettings.repoPath
    @State private var hub = HubConfig.load() ?? HubConfig()
    @State private var launchAtLogin = AppSettings.launchAtLogin
    @State private var legacyAgent = AppSettings.hasLegacyAgent
    @State private var message: String?
    @State private var showToken = false

    var body: some View {
        Form {
            Section("Screen") {
                Picker("Kind", selection: $hub.kind) {
                    Text("Raspberry Pi").tag("pi")
                    Text("ESP32 (Waveshare)").tag("esp32")
                }
                TextField("Address", text: $hub.host, prompt: Text("deskhub.local"))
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

            Section("App") {
                HStack {
                    TextField("Project folder (holds companion/config.toml)", text: $repoPath)
                    Button("Choose…") { chooseFolder() }
                }
                Toggle("Open DeskHub at login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, on in setLogin(on) }
                if legacyAgent {
                    HStack {
                        Label("The old companion's LaunchAgent is installed; it starts a second companion.",
                              systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Remove") {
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
                Button("Save and reconnect") { save() }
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
        let config = AppSettings.configURL
        do {
            if !FileManager.default.fileExists(atPath: config.path) {
                // First run: start from the example so every other section is there.
                let example = AppSettings.companionDir.appendingPathComponent("config.example.toml")
                try FileManager.default.copyItem(at: example, to: config)
            }
            try hub.save(to: config)
            message = "Saved: \(config.path)"
            HubBridge.shared.reconnectHub()
        } catch {
            message = "Couldn't save: \(error.localizedDescription)"
        }
    }

    private func setLogin(_ on: Bool) {
        do {
            try AppSettings.setLaunchAtLogin(on)
            message = nil
        } catch {
            message = "Couldn't change opening at login (the app has to be in Applications): \(error.localizedDescription)"
        }
        launchAtLogin = AppSettings.launchAtLogin
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: repoPath)
        panel.message = "Choose the deskhub-mac-pi folder (the one with companion/ in it)"
        if panel.runModal() == .OK, let url = panel.url { repoPath = url.path }
    }
}
