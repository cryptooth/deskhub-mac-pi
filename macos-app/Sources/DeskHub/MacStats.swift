import Darwin
import Foundation
import IOKit

/// Step 2 of NATIVE_PLAN.md: the Mac's own numbers for the hub's stats page, read
/// natively once a second: CPU, Apple GPU load, memory, disk, network, the chip's
/// temperature and the fans. Sent as the `stats` message (Python's copy is dropped).
final class MacStats: @unchecked Sendable {
    static let shared = MacStats()

    private let q = DispatchQueue(label: "deskhub.stats")
    private var timer: DispatchSourceTimer?
    private var lastTicks: [UInt64]?          // user+system, idle (summed over cores)
    private var lastNet: (rx: UInt64, tx: UInt64, at: TimeInterval)?
    private var gpu = (load: -1, at: 0.0)     // ioreg read every 2 s is plenty
    private var thermal = (cpu: -1.0, fan: -1.0, at: 0.0)
    private let cpuName = MacStats.sysctlString("machdep.cpu.brand_string") ?? "Mac"
    private let gpuName = MacStats.appleGPUName()
    private let sensors = TempSensors()
    private let smc = SMC()

    func start() {
        q.async {
            guard self.timer == nil else { return }
            HubBridge.shared.own("stats")
            _ = self.cpuPercent()                       // first sample sets the baseline
            _ = self.netRates()
            let t = DispatchSource.makeTimerSource(queue: self.q)
            t.schedule(deadline: .now() + 1, repeating: 1)
            t.setEventHandler { self.tick() }   // a singleton
            t.resume()
            self.timer = t
        }
    }

    private func tick() {
        HubBridge.shared.send(json: sample())
    }

    func sample() -> [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime
        var msg: [String: Any] = ["type": "stats", "cpu_name": Self.ascii(cpuName, 40),
                                  "gpu_name": Self.ascii(gpuName ?? "", 40)]
        msg["cpu"] = Self.round1(cpuPercent())
        let (used, total) = memory()
        msg["ram_used"] = Self.round2(used)
        msg["ram_total"] = Self.round1(total)
        let net = netRates()
        msg["net_down"] = Self.round1(net.down)
        msg["net_up"] = Self.round1(net.up)
        if let d = disk() {
            msg["disk"] = Self.round1(d.pct)
            msg["disk_used"] = Self.round1(d.used)
            msg["disk_total"] = Self.round1(d.total)
        }
        if gpuName != nil {
            if now - gpu.at >= 2 { gpu = (Self.appleGPULoad() ?? -1, now) }
            if gpu.load >= 0 { msg["gpu"] = gpu.load }
        }
        if now - thermal.at >= 3 {
            thermal = (sensors.chipTemperature() ?? -1, smc.fanRPM() ?? -1, now)
        }
        if thermal.cpu >= 0 { msg["cpu_temp"] = Int(thermal.cpu.rounded()) }
        if thermal.fan >= 0 { msg["fan_rpm"] = Int(thermal.fan.rounded()) }
        return msg
    }

    // MARK: CPU

    private func cpuPercent() -> Double {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return 0 }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: info)), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride)) }
        var busy: UInt64 = 0, idle: UInt64 = 0
        for c in 0..<Int(count) {
            let base = c * Int(CPU_STATE_MAX)
            busy += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
                  + UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
                  + UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            idle += UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
        }
        defer { lastTicks = [busy, idle] }
        guard let last = lastTicks, busy >= last[0], idle >= last[1] else { return 0 }
        let db = Double(busy - last[0]), di = Double(idle - last[1])
        return db + di > 0 ? 100 * db / (db + di) : 0
    }

    // MARK: memory (GB): app memory + wired + compressed, like Activity Monitor's "Memory Used"

    private func memory() -> (Double, Double) {
        let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        var stats = vm_statistics64()
        var n = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &n) }
        }
        guard r == KERN_SUCCESS else { return (0, total) }
        let page = Double(vm_kernel_page_size)
        let app = Double(stats.internal_page_count) - Double(stats.purgeable_count)
        let used = (app + Double(stats.wire_count) + Double(stats.compressor_page_count)) * page / 1_073_741_824
        return (min(max(used, 0), total), total)
    }

    // MARK: disk: the startup disk as Finder counts it

    private func disk() -> (pct: Double, used: Double, total: Double)? {
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]
        guard let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: keys),
              let total = v.volumeTotalCapacity, total > 0,
              let free = v.volumeAvailableCapacityForImportantUsage else { return nil }
        let used = Double(total) - Double(free)
        return (100 * used / Double(total), used / 1e9, Double(total) / 1e9)
    }

    // MARK: network (KB/s), all interfaces but loopback

    private func netRates() -> (down: Double, up: Double) {
        var rx: UInt64 = 0, tx: UInt64 = 0
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return (0, 0) }
        defer { freeifaddrs(ifap) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = p.pointee
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0, let data = ifa.ifa_data else { continue }
            let d = data.assumingMemoryBound(to: if_data.self).pointee
            rx += UInt64(d.ifi_ibytes); tx += UInt64(d.ifi_obytes)
        }
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastNet = (rx, tx, now) }
        guard let last = lastNet, now > last.at else { return (0, 0) }
        let dt = now - last.at
        // if_data counters are 32-bit and wrap; a wrap reads as one quiet second.
        let down = rx >= last.rx ? Double(rx - last.rx) / dt / 1024 : 0
        let up = tx >= last.tx ? Double(tx - last.tx) / dt / 1024 : 0
        return (down, up)
    }

    // MARK: Apple GPU (IOAccelerator PerformanceStatistics, no sudo)

    private static func accelerator<T>(_ body: (io_registry_entry_t) -> T?) -> T? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let e = IOIteratorNext(it), e != 0 {
            defer { IOObjectRelease(e) }
            if let v = body(e) { return v }
        }
        return nil
    }

    private static func appleGPULoad() -> Int? {
        accelerator { e in
            guard let perf = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else { return nil }
            return (perf["Device Utilization %"] as? NSNumber)?.intValue
        }
    }

    private static func appleGPUName() -> String? {
        accelerator { e in
            guard appleGPULoadFor(e) else { return nil }
            let model = IORegistryEntryCreateCFProperty(e, "model" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            if let s = model as? String { return s }
            if let d = model as? Data { return String(decoding: d.prefix { $0 != 0 }, as: UTF8.self) }
            return "Apple GPU"
        }
    }

    private static func appleGPULoadFor(_ e: io_registry_entry_t) -> Bool {
        let perf = IORegistryEntryCreateCFProperty(e, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        return perf?["Device Utilization %"] != nil
    }

    // MARK: helpers

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    /// The hub's fonts are ASCII + a few symbols: fold accents, drop the rest.
    static func ascii(_ s: String, _ max: Int) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: nil)
        return String(String(folded.unicodeScalars.filter { $0.isASCII && $0.value >= 32 }).prefix(max))
    }

    private static func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
}

// MARK: - chip temperature (Apple Silicon HID sensors; no sudo)

@_silgen_name("IOHIDEventSystemClientCreate")
private func HIDClientCreate(_ a: CFAllocator?) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventSystemClientSetMatching")
private func HIDClientSetMatching(_ c: AnyObject, _ m: CFDictionary) -> Int32
@_silgen_name("IOHIDEventSystemClientCopyServices")
private func HIDClientCopyServices(_ c: AnyObject) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty")
private func HIDServiceCopyProperty(_ s: AnyObject, _ k: CFString) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDServiceClientCopyEvent")
private func HIDServiceCopyEvent(_ s: AnyObject, _ t: Int64, _ o: Int32, _ ts: Int64) -> Unmanaged<AnyObject>?
@_silgen_name("IOHIDEventGetFloatValue")
private func HIDEventGetFloat(_ e: AnyObject, _ f: Int32) -> Double

private final class TempSensors {
    private let kTemperature: Int64 = 15     // kIOHIDEventTypeTemperature
    private var client: AnyObject?

    init() {
        guard let c = HIDClientCreate(kCFAllocatorDefault)?.takeRetainedValue() else { return }
        _ = HIDClientSetMatching(c, ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary)
        client = c
    }

    /// The hottest die sensor ("PMU tdie*"; on Intel-style names, "CPU"/"SOC"), in °C.
    func chipTemperature() -> Double? {
        guard let client, let services = HIDClientCopyServices(client)?.takeRetainedValue() as? [AnyObject] else { return nil }
        var best: Double?
        for s in services {
            let name = (HIDServiceCopyProperty(s, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            guard name.contains("tdie") || name.hasPrefix("CPU") || name.hasPrefix("SOC") || name.contains("pACC")
                    || name.contains("eACC") else { continue }
            guard let ev = HIDServiceCopyEvent(s, kTemperature, 0, 0)?.takeRetainedValue() else { continue }
            let t = HIDEventGetFloat(ev, Int32(kTemperature << 16))
            if t > 5, t < 130 { best = max(best ?? t, t) }
        }
        return best
    }
}

// MARK: - fans (AppleSMC; read-only, no sudo)

private final class SMC {
    private struct KeyInfo { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var attr: UInt8 = 0; var pad: (UInt8, UInt8, UInt8) = (0, 0, 0) }
    private struct Packet {
        var key: UInt32 = 0
        var vers: (UInt8, UInt8, UInt8, UInt8, UInt16) = (0, 0, 0, 0, 0)
        var pLimit: (UInt16, UInt16, UInt32, UInt32, UInt32) = (0, 0, 0, 0, 0)
        var info = KeyInfo()
        var result: UInt8 = 0, status: UInt8 = 0, cmd: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (UInt64, UInt64, UInt64, UInt64) = (0, 0, 0, 0)
    }
    private var conn: io_connect_t = 0

    init() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard svc != 0 else { return }
        defer { IOObjectRelease(svc) }
        if IOServiceOpen(svc, mach_task_self_, 0, &conn) != KERN_SUCCESS { conn = 0 }
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    private func call(_ p: inout Packet) -> Packet? {
        var out = Packet()
        var size = MemoryLayout<Packet>.stride
        let r = IOConnectCallStructMethod(conn, 2, &p, MemoryLayout<Packet>.stride, &out, &size)
        return r == KERN_SUCCESS && out.result == 0 ? out : nil
    }

    private static func fourcc(_ s: String) -> UInt32 { s.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

    private func read(_ key: String) -> (type: UInt32, bytes: [UInt8])? {
        guard conn != 0 else { return nil }
        var i = Packet(); i.key = Self.fourcc(key); i.cmd = 9          // key info
        guard let info = call(&i) else { return nil }
        var r = Packet(); r.key = i.key; r.info.dataSize = info.info.dataSize; r.cmd = 5   // read
        guard let o = call(&r) else { return nil }
        var b = o.bytes
        let arr = withUnsafeBytes(of: &b) { Array($0.prefix(Int(min(info.info.dataSize, 32)))) }
        return (info.info.dataType, arr)
    }

    private func number(_ key: String) -> Double? {
        guard let (t, b) = read(key) else { return nil }
        switch t {
        case Self.fourcc("flt ") where b.count == 4: return Double(b.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        case Self.fourcc("ui8 ") where b.count >= 1: return Double(b[0])
        case Self.fourcc("fpe2") where b.count == 2: return Double((UInt16(b[0]) << 8) | UInt16(b[1])) / 4
        default: return nil
        }
    }

    /// The fastest fan's speed, or nil on a Mac without fans (a MacBook Air).
    func fanRPM() -> Double? {
        guard let n = number("FNum"), n >= 1 else { return nil }
        let rpms = (0..<min(Int(n), 4)).compactMap { number("F\($0)Ac") }
        return rpms.max()
    }
}
