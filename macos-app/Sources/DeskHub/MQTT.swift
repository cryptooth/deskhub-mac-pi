import Foundation
import Network
import Security

/// A small MQTT 3.1.1 client (QoS 0) over TLS, for Bambu printers. The printer's own
/// certificate is self-signed, so LAN connections accept any certificate (like the
/// Python companion did); cloud connections verify it normally.
final class MQTTClient: @unchecked Sendable {
    enum Event { case connected, refused(Int), disconnected(String), message(topic: String, payload: Data) }

    private let host: String, port: UInt16, clientID: String, user: String, password: String
    private let verifyCert: Bool
    private let q: DispatchQueue
    private var conn: NWConnection?
    private var buffer = Data()
    private var pinger: DispatchSourceTimer?
    private var open = false
    var onEvent: ((Event) -> Void)?

    init(host: String, port: UInt16 = 8883, clientID: String, user: String, password: String,
         verifyCert: Bool, queue: DispatchQueue) {
        self.host = host; self.port = port; self.clientID = clientID; self.user = user; self.password = password
        self.verifyCert = verifyCert; self.q = queue
    }

    func connect() {
        let tls = NWProtocolTLS.Options()
        if !verifyCert {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, done in done(true) }, q)
        }
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 10
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                             using: NWParameters(tls: tls, tcp: tcp))
        conn = c
        c.stateUpdateHandler = { [weak self] st in
            guard let self, self.conn === c else { return }
            switch st {
            case .ready:
                self.sendConnect()
                self.receive(c)
            case .failed(let e): self.close("\(e)")
            case .waiting(let e): self.close("\(e)")
            default: break
            }
        }
        c.start(queue: q)
    }

    func close(_ why: String = "closed") {
        guard let c = conn else { return }
        conn = nil
        pinger?.cancel(); pinger = nil
        if open { c.send(content: Data([0xE0, 0x00]), completion: .idempotent) }    // DISCONNECT
        c.cancel()
        open = false
        buffer.removeAll()
        onEvent?(.disconnected(why))
    }

    // MARK: packets

    private static func remaining(_ n: Int) -> Data {
        var n = n, out = Data()
        repeat {
            var b = UInt8(n % 128); n /= 128
            if n > 0 { b |= 0x80 }
            out.append(b)
        } while n > 0
        return out
    }

    private static func str(_ s: String) -> Data {
        let u = Data(s.utf8)
        return Data([UInt8(u.count >> 8), UInt8(u.count & 0xff)]) + u
    }

    private func send(_ type: UInt8, _ body: Data) {
        conn?.send(content: Data([type]) + Self.remaining(body.count) + body, completion: .contentProcessed { _ in })
    }

    private func sendConnect() {
        var v = Self.str("MQTT")
        v.append(4)                                   // protocol level 3.1.1
        v.append(0xC2)                                // user name, password, clean session
        v.append(contentsOf: [0, 30])                 // keepalive 30 s
        send(0x10, v + Self.str(clientID) + Self.str(user) + Self.str(password))
    }

    func subscribe(_ topic: String) {
        send(0x82, Data([0, 1]) + Self.str(topic) + Data([0]))
    }

    func publish(_ topic: String, _ payload: String) {
        send(0x30, Self.str(topic) + Data(payload.utf8))
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            guard let self, self.conn === c else { return }
            if let data { self.buffer.append(data); self.parse() }
            if done || err != nil { self.close(err.map { "\($0)" } ?? "closed by the printer"); return }
            self.receive(c)
        }
    }

    private func parse() {
        while buffer.count >= 2 {
            let b = Array(buffer.prefix(6))
            var mult = 1, len = 0, i = 1
            var complete = false
            while i < b.count {
                len += Int(b[i] & 0x7f) * mult
                mult *= 128
                if b[i] & 0x80 == 0 { complete = true; break }
                i += 1
            }
            guard complete else { return }
            let start = buffer.startIndex + i + 1
            guard buffer.count >= i + 1 + len else { return }
            let type = b[0] >> 4
            let body = buffer.subdata(in: start..<(start + len))
            buffer.removeSubrange(buffer.startIndex..<(start + len))
            handle(type, body)
        }
    }

    private func handle(_ type: UInt8, _ body: Data) {
        switch type {
        case 2:                                      // CONNACK
            let rc = body.count >= 2 ? Int(body[body.startIndex + 1]) : 255
            if rc == 0 {
                open = true
                let t = DispatchSource.makeTimerSource(queue: q)
                t.schedule(deadline: .now() + 20, repeating: 20)
                t.setEventHandler { [weak self] in self?.send(0xC0, Data()) }   // PINGREQ
                t.resume()
                pinger = t
                onEvent?(.connected)
            } else {
                onEvent?(.refused(rc))
                close("refused (\(rc))")
            }
        case 3:                                      // PUBLISH (QoS 0)
            guard body.count >= 2 else { return }
            let tl = Int(body[body.startIndex]) << 8 | Int(body[body.startIndex + 1])
            guard body.count >= 2 + tl else { return }
            let topic = String(decoding: body.subdata(in: (body.startIndex + 2)..<(body.startIndex + 2 + tl)), as: UTF8.self)
            onEvent?(.message(topic: topic, payload: body.subdata(in: (body.startIndex + 2 + tl)..<body.endIndex)))
        default:
            break                                    // SUBACK, PINGRESP
        }
    }
}

/// Secrets the setup tools saved with Python's keyring (macOS login keychain).
enum Keychain {
    static func get(service: String, account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// Whether an item is there, without reading the secret (no keychain prompt).
    static func exists(service: String, account: String) -> Bool {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnAttributes as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess
    }

    @discardableResult
    static func set(service: String, account: String, value: String) -> Bool {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        let data = Data(value.utf8)
        if SecItemUpdate(base as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
        var add = base; add[kSecValueData as String] = data
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func delete(service: String, account: String) {
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: account] as CFDictionary)
    }
}
