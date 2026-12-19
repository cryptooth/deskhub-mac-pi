import AppKit
import Foundation

/// A live picture of the hub's screen (its /screenshot endpoint), refreshed while the
/// menu is open. A click on it is sent back as a tap (/tap), so the hub can be used from here.
@MainActor
final class HubPreview: ObservableObject {
    @Published private(set) var image: NSImage?
    @Published private(set) var pixelSize = CGSize(width: 800, height: 480)
    @Published private(set) var error: String?

    private var timer: Timer?
    private var loading = false
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 4
        return URLSession(configuration: c)
    }()

    func start() {
        guard timer == nil else { return }
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func refresh() {
        guard !loading, let url = endpoint("screenshot") else { return }
        loading = true
        Task {
            defer { loading = false }
            do {
                let (data, resp) = try await session.data(from: url)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else {
                    error = code == 403 ? "Wrong token (403)" : "The screen didn't answer (HTTP \(code))"
                    return
                }
                guard let img = NSImage(data: data), let rep = img.representations.first else {
                    error = "Couldn't read the picture"
                    return
                }
                pixelSize = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
                image = img
                error = nil
            } catch {
                self.error = "Can't reach the screen"
            }
        }
    }

    /// point: in the hub's own pixels.
    func tap(at point: CGPoint) {
        let x = Int(point.x.rounded()), y = Int(point.y.rounded())
        guard x >= 0, y >= 0, x < Int(pixelSize.width), y < Int(pixelSize.height),
              let url = endpoint("tap", extra: [URLQueryItem(name: "x", value: "\(x)"),
                                                URLQueryItem(name: "y", value: "\(y)")])
        else { return }
        Task {
            _ = try? await session.data(from: url)
            try? await Task.sleep(nanoseconds: 350_000_000)
            refresh()
        }
    }

    private func endpoint(_ path: String, extra: [URLQueryItem] = []) -> URL? {
        guard let cfg = HubConfig.load(), !cfg.host.isEmpty,
              var comps = URLComponents(string: "http://\(cfg.host)/\(path)")
        else { return nil }
        comps.queryItems = [URLQueryItem(name: "token", value: cfg.token)] + extra
        return comps.url
    }
}
