import Foundation
import Network

/// The app's link to the hub (the hub takes one companion at a time). Every feature
/// sends its messages with `send(json:)` / `send(binary:)` and takes the hub's
/// commands with `onHub(_:_:)`.
///
/// All state lives on `q`; status changes are published on the main actor.
final class HubBridge: @unchecked Sendable {
    static let shared = HubBridge()

    enum Link: Equatable {
        case idle
        case connecting(String)        // host
        case connected(String)         // hub firmware version
        case refused                   // the hub closed on our hello: wrong token
        case unreachable(String)       // reason, retrying
    }

    /// Kept from the Python years: features still declare the types they send.
    func own(_ type: String) {}

    /// Run each time the hub link comes up (after hello_ok), e.g. to resend state.
    func onReady(_ f: @escaping () -> Void) { q.async { self.readyHandlers.append(f) } }

    /// Hub messages of this type (commands such as "media" or "shortcut"). The handler runs on the bridge queue with the parsed JSON.
    func onHub(_ type: String, _ f: @escaping ([String: Any]) -> Void) { q.async { self.hubHandlers[type] = f } }

    /// A binary frame for the hub (cover art: ART1...).
    func send(binary: Data) { q.async { if self.hubReady { self.hub?.send(.data(binary)) { _ in } } } }

    func ownBinary(_ magic: String) {}

    private var hubHandlers: [String: ([String: Any]) -> Void] = [:]
    private var readyHandlers: [() -> Void] = []

    /// Called on the main actor.
    var onLink: ((Link) -> Void)?

    private let q = DispatchQueue(label: "deskhub.bridge")

    // Hub side
    private var session: URLSession?
    private var hub: URLSessionWebSocketTask?
    private var hubOpened = false
    private var hubReady = false
    private var hubVersion = "?"
    private var generation = 0
    private var retryDelay: TimeInterval = 2
    private var wantHub = false
    private var timer: DispatchSourceTimer?
    private let delegate = HubSocketDelegate()

    // ---- hub link -------------------------------------------------------

    func connectHub() {
        q.async {
            self.wantHub = true
            self.retryDelay = 2
            self.openHub()
        }
    }

    /// Re-read config.toml and connect again (after the settings change).
    func reconnectHub() {
        q.async {
            self.wantHub = true
            self.retryDelay = 2
            self.closeHub()
            self.openHub()
        }
    }

    func send(json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json),
              let s = String(data: data, encoding: .utf8) else { return }
        q.async { if self.hubReady { self.hub?.send(.string(s)) { _ in } } }
    }

    private func openHub() {
        guard hub == nil else { return }
        guard let cfg = HubConfig.load(), !cfg.host.isEmpty,
              let url = URL(string: "ws://\(cfg.host)/ws") else {
            publish(.unreachable("no screen address in config.toml"))
            return
        }
        generation += 1
        let gen = generation
        if session == nil {
            let conf = URLSessionConfiguration.ephemeral
            conf.timeoutIntervalForRequest = 10
            session = URLSession(configuration: conf, delegate: delegate, delegateQueue: nil)
        }
        delegate.onOpen = { [weak self] in self?.q.async { if gen == self?.generation { self?.hubOpened = true } } }
        let task = session!.webSocketTask(with: url)
        task.maximumMessageSize = 4 << 20
        hub = task
        hubOpened = false
        hubReady = false
        publish(.connecting(cfg.host))
        task.resume()
        task.send(.string("{\"type\":\"hello\",\"token\":\(Self.jsonString(cfg.token))}")) { [weak self] err in
            if let err { self?.q.async { self?.hubFailed(gen, err.localizedDescription) } }
        }
        receiveHub(task, gen: gen)
        startTimer()
    }

    private func receiveHub(_ task: URLSessionWebSocketTask, gen: Int) {
        task.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard gen == self.generation else { return }
                switch result {
                case .failure(let err):
                    self.hubFailed(gen, err.localizedDescription)
                    return
                case .success(let msg):
                    self.fromHub(msg)
                }
                self.receiveHub(task, gen: gen)
            }
        }
    }

    private func fromHub(_ msg: URLSessionWebSocketTask.Message) {
        switch msg {
        case .string(let s):
            let data = Data(s.utf8)
            if !hubReady {
                guard Self.messageType(data) == "hello_ok" else { return }
                hubReady = true
                retryDelay = 2
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let v = obj["version"] as? String { hubVersion = v }
                publish(.connected(hubVersion))
                readyHandlers.forEach { $0() }
                return
            }
            if let t = Self.messageType(data), let h = hubHandlers[t] {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { h(obj) }
                return
            }
        case .data:
            break
        @unknown default:
            break
        }
    }

    private func hubFailed(_ gen: Int, _ reason: String) {
        guard gen == generation, hub != nil else { return }
        let refused = hubOpened && !hubReady
        closeHub()
        publish(refused ? .refused : .unreachable(reason))
        guard wantHub else { return }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 30)
        q.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.wantHub, self.hub == nil else { return }
            self.openHub()
        }
    }

    private func closeHub() {
        generation += 1
        hub?.cancel(with: .goingAway, reason: nil)
        hub = nil
        hubReady = false
        hubOpened = false
    }

    /// Every 5 s: a WebSocket ping (notices a dead link) and a "ping" message (keeps the
    /// hub showing the Mac online).
    private func startTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in
            guard let self, let hub = self.hub, self.hubReady else { return }
            let gen = self.generation
            hub.sendPing { err in
                if let err { self.q.async { self.hubFailed(gen, err.localizedDescription) } }
            }
            hub.send(.string("{\"type\":\"ping\"}")) { _ in }
        }
        t.resume()
        timer = t
    }

    private func publish(_ link: Link) {
        let cb = onLink
        DispatchQueue.main.async { cb?(link) }
    }

    // ---- helpers ----------------------------------------------------------

    /// The "type" of a JSON message, without parsing all of it when it is large.
    static func messageType(_ data: Data) -> String? {
        let head = data.prefix(256)
        guard let s = String(data: head, encoding: .utf8),
              let r = s.range(of: "\"type\"") else {
            return (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["type"] as? String
        }
        var rest = s[r.upperBound...].drop { $0 == " " || $0 == ":" }
        guard rest.first == "\"" else { return nil }
        rest = rest.dropFirst()
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    static func jsonString(_ s: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast())
    }
}

/// Tells the bridge when the WebSocket opened (so a close right after our hello
/// can be told apart from a hub that isn't there).
final class HubSocketDelegate: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    var onOpen: (() -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didOpenWithProtocol protocol: String?) {
        onOpen?()
    }
}
