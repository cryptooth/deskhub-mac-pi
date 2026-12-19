import Foundation
import Network

/// The app's own link to the hub, and a local relay for the Python engine.
///
/// The hub takes one companion at a time, so the app holds that connection and the
/// Python companion connects to the app instead (ws://127.0.0.1:<port>/ws, same
/// protocol). Messages pass through both ways. As features move from Python to
/// Swift, the app sends them itself and drops Python's copies (see `ownedTypes`).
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

    /// Message types the app produces itself; Python's copies are not forwarded.
    /// Each native feature adds its type with `own(_:)`. See NATIVE_PLAN.md.
    private var ownedTypes: Set<String> = []

    /// From now on the app sends this message type itself; Python's copies are dropped,
    /// or handed to `fromPython` when given (to merge them, e.g. ICS feeds into the calendar).
    func own(_ type: String, fromPython: ((Data) -> Void)? = nil) {
        q.async {
            self.ownedTypes.insert(type)
            if let fromPython { self.pythonCopies[type] = fromPython }
        }
    }

    /// Run each time the hub link comes up (after hello_ok), e.g. to resend state.
    func onReady(_ f: @escaping () -> Void) { q.async { self.readyHandlers.append(f) } }

    /// Hub messages of this type (commands such as "media" or "shortcut") go to the
    /// app instead of Python. The handler runs on the bridge queue with the parsed JSON.
    func onHub(_ type: String, _ f: @escaping ([String: Any]) -> Void) { q.async { self.hubHandlers[type] = f } }

    /// A binary frame for the hub (cover art: ART1...).
    func send(binary: Data) { q.async { if self.hubReady { self.hub?.send(.data(binary)) { _ in } } } }

    /// Binary frames with this 4-byte magic ("ART1") now come from the app; Python's are dropped.
    func ownBinary(_ magic: String) { q.async { self.ownedMagics.insert(Data(magic.utf8)) } }

    private var ownedMagics: Set<Data> = []
    private var hubHandlers: [String: ([String: Any]) -> Void] = [:]
    private var pythonCopies: [String: (Data) -> Void] = [:]
    private var readyHandlers: [() -> Void] = []

    /// Called on the main actor.
    var onLink: ((Link) -> Void)?

    private let q = DispatchQueue(label: "deskhub.bridge")
    private var listener: NWListener?
    private var relayPort: UInt16 = 0

    // Python side
    private var py: NWConnection?
    private var pyGreeted = false        // Python said hello
    private var pyAnswered = false       // ...and got hello_ok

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

    // ---- relay for Python -----------------------------------------------

    /// Starts the local relay (once) and returns its port, or nil if it can't listen.
    func startRelay() -> UInt16? {
        if relayPort != 0 { return relayPort }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 4 << 20
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        guard let l = try? NWListener(using: params) else { return nil }
        let ready = DispatchSemaphore(value: 0)
        l.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed, .cancelled: ready.signal()
            default: break
            }
        }
        l.newConnectionHandler = { [weak self] conn in self?.acceptPython(conn) }
        l.start(queue: q)
        _ = ready.wait(timeout: .now() + 3)
        guard let port = l.port?.rawValue, port != 0 else { l.cancel(); return nil }
        listener = l
        relayPort = port
        return port
    }

    private func acceptPython(_ conn: NWConnection) {
        // One Python companion at a time: the newest wins (like the hub itself).
        py?.cancel()
        py = conn
        pyGreeted = false
        pyAnswered = false
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .failed, .cancelled:
                self.q.async { if self.py === conn { self.py = nil } }
            default: break
            }
        }
        conn.start(queue: q)
        receivePython(conn)
    }

    private func receivePython(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self, self.py === conn else { return }
            if let data, let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .text: self.fromPython(text: data)
                case .binary:
                    if self.pyAnswered && self.hubReady && !self.ownedMagics.contains(data.prefix(4)) {
                        self.hub?.send(.data(data)) { _ in }
                    }
                case .close: conn.cancel(); return
                default: break
                }
            }
            if error != nil { conn.cancel(); return }
            self.receivePython(conn)
        }
    }

    private func fromPython(text data: Data) {
        let type = Self.messageType(data)
        if !pyGreeted {
            // Python's hello carries config.toml's token; the app checks the real one
            // with the hub, so any hello from this Mac is fine here.
            guard type == "hello" else { return }
            pyGreeted = true
            answerPythonIfReady()
            return
        }
        if let type, let copy = pythonCopies[type] { copy(data); return }
        guard pyAnswered, hubReady, let type, !ownedTypes.contains(type),
              let s = String(data: data, encoding: .utf8) else { return }
        hub?.send(.string(s)) { _ in }
    }

    /// hello_ok once the hub link is up. Until then Python waits (and times out and
    /// retries on its own), which it logs as "hub not reachable".
    private func answerPythonIfReady() {
        guard pyGreeted, !pyAnswered, hubReady else { return }
        pyAnswered = true
        sendPython(text: "{\"type\":\"hello_ok\",\"version\":\"\(hubVersion)\"}")
    }

    private func sendPython(text: String) { sendPython(Data(text.utf8), opcode: .text) }

    private func sendPython(_ data: Data, opcode: NWProtocolWebSocket.Opcode) {
        guard let py, pyAnswered else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: opcode)
        let ctx = NWConnection.ContentContext(identifier: "msg", metadata: [meta])
        py.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }

    /// The hub forgets everything when the link drops, so Python must resend it all:
    /// closing its socket makes it reconnect and do just that.
    private func dropPython() {
        py?.cancel()
        py = nil
        pyGreeted = false
        pyAnswered = false
    }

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
            publish(.unreachable("config.toml'da ekran adresi yok"))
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
                answerPythonIfReady()
                readyHandlers.forEach { $0() }
                return
            }
            if let t = Self.messageType(data), let h = hubHandlers[t] {
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { h(obj) }
                return
            }
            if let t = Self.messageType(data), ownedTypes.contains(t) { return }   // for the app's own features
            sendPython(data, opcode: .text)
        case .data(let d):
            sendPython(d, opcode: .binary)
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
        dropPython()
    }

    /// Every 5 s: a WebSocket ping (notices a dead link) and a "ping" message (keeps the
    /// hub showing the Mac online even while Python restarts).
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
