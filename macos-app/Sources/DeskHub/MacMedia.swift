import AppKit
import Foundation

/// Step 3 of NATIVE_PLAN.md: now playing and the media keys.
///
/// macOS 15.4+ lets only Apple-signed programs read Now Playing directly, so this goes
/// through `media-control` (brew install media-control) for any app, and falls back to
/// Music and Spotify over AppleScript when it isn't installed.
final class MacMedia: @unchecked Sendable {
    static let shared = MacMedia()
    static let artSize = 280

    private let q = DispatchQueue(label: "deskhub.media")
    private var timer: DispatchSourceTimer?
    private let tool = Engine.which("media-control")
    private var key: [String]?
    private var artID: UInt32 = 0
    private var artFrame: Data?
    private var scriptApp: String?        // the AppleScript player last seen playing

    func start() {
        q.async {
            guard self.timer == nil else { return }
            Engine.log(self.tool.map { "now playing: \($0)" }
                       ?? "media-control not found (brew install media-control); only Music and Spotify will show",
                       "media")
            HubBridge.shared.own("media")
            HubBridge.shared.ownBinary("ART1")
            HubBridge.shared.onHub("media") { m in
                let cmd = m["cmd"] as? String ?? ""
                let value = (m["value"] as? NSNumber)?.intValue ?? 0
                MacMedia.shared.q.async { MacMedia.shared.command(cmd, value) }
            }
            // The hub keeps covers in RAM: send the current one again after a reconnect.
            HubBridge.shared.onReady { MacMedia.shared.q.async { if let f = MacMedia.shared.artFrame { HubBridge.shared.send(binary: f) } } }
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now(), repeating: 1)
            t.setEventHandler { self.tick() }
            t.resume()
            self.timer = t
        }
    }

    private func tick() {
        let (msg, frame) = snapshot()
        if let frame { HubBridge.shared.send(binary: frame) }
        HubBridge.shared.send(json: msg)
    }

    // MARK: reading

    private func readTool() -> [String: Any]? {
        guard let tool, let out = Engine.run(tool, ["get", "--now"], timeout: 4),
              let data = out.data(using: .utf8),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (info["title"] as? String)?.isEmpty == false else { return nil }
        return info
    }

    /// APPNAME is replaced with "Spotify" or "Music" (one compiled copy each).
    private static let script = """
    on run
      set appName to "APPNAME"
      using terms from application "Music"
        tell application appName
          with timeout of 3 seconds
          if player state is stopped then return ""
          set t to current track
          set out to (name of t) & linefeed & (artist of t) & linefeed & (album of t) & linefeed
          set out to out & (player position as string) & linefeed
          if appName is "Spotify" then
            set out to out & ((duration of t) / 1000 as string) & linefeed
          else
            set out to out & (duration of t as string) & linefeed
          end if
          set out to out & (player state is playing as string)
          return out
          end timeout
        end tell
      end using terms from
    end run
    """

    private static let players: [(name: String, bundle: String)] = [("Spotify", "com.spotify.client"), ("Music", "com.apple.Music")]

    private func readScript() -> [String: Any]? {
        for (app, bundle) in Self.players {
            // Asking a player that isn't running would launch it; checking costs nothing.
            guard Engine.isRunning(bundle),
                  let out = Engine.appleScript(Self.script.replacingOccurrences(of: "APPNAME", with: app)) else { continue }
            let lines = out.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
            guard lines.count >= 6, !lines[0].isEmpty else { continue }
            func num(_ s: String) -> Double { Double(s.replacingOccurrences(of: ",", with: ".")) ?? 0 }
            scriptApp = app
            return ["title": lines[0], "artist": lines[1], "album": lines[2], "elapsedTimeNow": num(lines[3]),
                    "duration": num(lines[4]), "playing": lines[5].trimmingCharacters(in: .whitespaces) == "true",
                    "bundleIdentifier": app == "Spotify" ? "com.spotify.client" : "com.apple.Music"]
        }
        return nil
    }

    func snapshot() -> ([String: Any], Data?) {
        guard let info = tool != nil ? readTool() : readScript() else { return (["type": "media", "active": false], nil) }
        let num = { (k: String) -> Double? in (info[k] as? NSNumber)?.doubleValue }
        let dur = num("duration") ?? 0
        var pos: Double
        if let p = num("elapsedTimeNow") {
            pos = p
        } else {
            pos = num("elapsedTime") ?? 0
            if info["playing"] as? Bool == true, let ts = num("timestamp"), ts > 1e9 {
                pos += max(0, Date().timeIntervalSince1970 - ts)
            }
        }
        if dur > 0 { pos = min(pos, dur) }

        var newFrame: Data?
        let k = [info["title"] as? String ?? "", info["artist"] as? String ?? "", info["album"] as? String ?? ""]
        let art = info["artworkData"] as? String
        if k != key || (art != nil && artID == 0) {
            if k != key { key = k; artID = 0; artFrame = nil }
            if let art, let raw = Data(base64Encoded: art) {
                let id = (crc32(raw) & 0x7FFF_FFFF) == 0 ? 1 : crc32(raw) & 0x7FFF_FFFF
                if let f = Self.artFrame(id: id, image: raw) {
                    artID = id; artFrame = f; newFrame = f
                }
            }
        }
        let bundle = (info["parentApplicationBundleIdentifier"] as? String) ?? (info["bundleIdentifier"] as? String) ?? ""
        let msg: [String: Any] = [
            "type": "media", "active": true,
            "playing": info["playing"] as? Bool ?? false,
            "title": Engine.ascii(info["title"] as? String, 120),
            "artist": Engine.ascii(info["artist"] as? String, 90),
            "album": Engine.ascii(info["album"] as? String, 90),
            "source": Self.source(bundle),
            "pos": Int(pos), "dur": Int(dur), "can_seek": dur > 0, "art_id": Int(artID),
        ]
        return (msg, newFrame)
    }

    private static let bundles: [String: String] = [
        "com.apple.music": "Music", "com.spotify.client": "Spotify", "com.apple.safari": "Safari",
        "com.google.chrome": "Chrome", "org.mozilla.firefox": "Firefox", "com.microsoft.edgemac": "Edge",
        "com.brave.browser": "Brave", "company.thebrowser.browser": "Arc", "com.apple.podcasts": "Podcasts",
        "com.apple.tv": "TV", "org.videolan.vlc": "VLC", "com.apple.quicktimeplayerx": "QuickTime",
        "com.tidal.desktop": "TIDAL", "com.hnc.discord": "Discord",
    ]

    private static func source(_ bundle: String) -> String {
        let low = bundle.lowercased()
        if let n = bundles[low] { return n }
        let name = low.split(separator: ".").last.map(String.init) ?? ""
        let s = Engine.ascii(name.capitalized, 24)
        return s.isEmpty ? "Media" : s
    }

    // MARK: control

    func command(_ cmd: String, _ value: Int) {
        if let tool {
            let args: [String]? = ["toggle": ["toggle-play-pause"], "next": ["next-track"], "prev": ["previous-track"],
                                   "seek": ["seek", String(value)]][cmd]
            if let args { Engine.run(tool, args, timeout: 4) }
            return
        }
        let app = scriptApp ?? "Music"
        let verbs = ["toggle": "playpause", "next": "next track", "prev": "previous track"]
        if let v = verbs[cmd] {
            Engine.appleScript("tell application \"\(app)\" to \(v)")
        } else if cmd == "seek" {
            Engine.appleScript("tell application \"\(app)\" to set player position to \(value)")
        }
    }

    // MARK: cover art: the hub's ART1 frame

    /// Center-cropped, resized, packed: "ART1" | u32 id | u16 w | u16 h | RGB565 little-endian.
    static func artFrame(id: UInt32, image raw: Data, magic: String = "ART1", size: Int = artSize) -> Data? {
        guard let src = NSImage(data: raw)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let side = min(src.width, src.height)
        guard let square = src.cropping(to: CGRect(x: (src.width - side) / 2, y: (src.height - side) / 2,
                                                   width: side, height: side)) else { return nil }
        var px = [UInt8](repeating: 0, count: size * size * 4)
        guard let ctx = CGContext(data: &px, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(square, in: CGRect(x: 0, y: 0, width: size, height: size))
        var out = Data(magic.utf8)
        var hdr = [UInt8](repeating: 0, count: 8)
        hdr[0] = UInt8(id & 0xff); hdr[1] = UInt8(id >> 8 & 0xff); hdr[2] = UInt8(id >> 16 & 0xff); hdr[3] = UInt8(id >> 24)
        hdr[4] = UInt8(size & 0xff); hdr[5] = UInt8(size >> 8); hdr[6] = UInt8(size & 0xff); hdr[7] = UInt8(size >> 8)
        out.append(contentsOf: hdr)
        var body = [UInt8](repeating: 0, count: size * size * 2)
        for i in 0..<(size * size) {
            let r = UInt16(px[i * 4]), g = UInt16(px[i * 4 + 1]), b = UInt16(px[i * 4 + 2])
            let v = ((r & 0xF8) << 8) | ((g & 0xFC) << 3) | (b >> 3)
            body[i * 2] = UInt8(v & 0xff); body[i * 2 + 1] = UInt8(v >> 8)
        }
        out.append(contentsOf: body)
        return out
    }
}

/// zlib's CRC-32 (cover ids only need to change with the picture).
func crc32(_ data: Data) -> UInt32 {
    struct T { static let table: [UInt32] = (0..<256).map { n -> UInt32 in
        var c = UInt32(n)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    } }
    var c: UInt32 = 0xFFFF_FFFF
    for b in data { c = T.table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8) }
    return c ^ 0xFFFF_FFFF
}
