import AppKit
import SwiftUI

/// The companion's output, newest at the bottom.
struct LogView: View {
    @EnvironmentObject private var companion: Companion

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(companion.lines.enumerated()), id: \.offset) { i, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(for: line))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: companion.lines.count) { _, n in
                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
                .onAppear {
                    if !companion.lines.isEmpty { proxy.scrollTo(companion.lines.count - 1, anchor: .bottom) }
                }
            }
            Divider()
            HStack {
                Text("\(companion.lines.count) satır").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Kopyala") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(companion.lines.joined(separator: "\n"), forType: .string)
                }
                Button("Temizle") { companion.clearLog() }
            }
            .padding(8)
        }
        .frame(minWidth: 520, minHeight: 300)
    }

    private func color(for line: String) -> Color {
        if line.contains(" ERROR ") || line.contains("Traceback") { return .red }
        if line.contains(" WARNING ") { return .orange }
        if line.hasPrefix("—") { return .secondary }
        return .primary
    }
}
