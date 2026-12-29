import Foundation
import AgentbarCore

/// Samples interface byte counters and exposes a compact "↓rx ↑tx" string for
/// the status item title. The 2s timer exists only while the speedometer is
/// enabled — turning it off in the menu returns the app to zero extra wakeups.
final class NetworkSpeedMonitor {
    private(set) var enabled = false
    /// "↓1.2M ↑48K", or nil until two samples exist (a rate needs a delta).
    private(set) var text: String?
    var onUpdate: (() -> Void)?

    private var timer: Timer?
    private var lastSample: (rx: UInt64, tx: UInt64, at: Date)?

    func setEnabled(_ on: Bool) {
        enabled = on
        timer?.invalidate(); timer = nil
        lastSample = nil
        text = nil
        guard on else { return }
        lastSample = Self.readCounters().map { ($0.rx, $0.tx, Date()) }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            self?.tick()
        }
        t.tolerance = 0.5
        // .common: keep ticking while the status menu is open (tracking mode).
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        guard let now = Self.readCounters() else { return }
        let at = Date()
        defer { lastSample = (now.rx, now.tx, at) }
        guard let last = lastSample else { return }
        let elapsed = at.timeIntervalSince(last.at)
        let down = NetSpeed.rate(previous: last.rx, current: now.rx, over: elapsed)
        let up = NetSpeed.rate(previous: last.tx, current: now.tx, over: elapsed)
        text = "↓\(NetSpeed.compact(down)) ↑\(NetSpeed.compact(up))"
        onUpdate?()
    }

    /// Cumulative rx/tx since the last reboot, from the 64-bit counters in
    /// NET_RT_IFLIST2 — the getifaddrs counters below are 32-bit and wrap
    /// every 4 GB, fine for a 2s speed delta but useless as a running total.
    /// Same interface exclusions as `readCounters`.
    static func totalsSinceBoot() -> (rx: UInt64, tx: UInt64)? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var len = 0
        guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: len)
        guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return nil }
        var rx: UInt64 = 0, tx: UInt64 = 0
        buf.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            // Route messages aren't 8-byte aligned — copy each header out
            // instead of loading if_msghdr2 (which holds 64-bit fields) in place.
            while offset + MemoryLayout<if_msghdr>.size <= len {
                var head = if_msghdr()
                memcpy(&head, base + offset, MemoryLayout<if_msghdr>.size)
                guard head.ifm_msglen > 0 else { break }
                defer { offset += Int(head.ifm_msglen) }
                guard Int32(head.ifm_type) == RTM_IFINFO2,
                      offset + MemoryLayout<if_msghdr2>.size <= len else { continue }
                var ifm = if_msghdr2()
                memcpy(&ifm, base + offset, MemoryLayout<if_msghdr2>.size)
                guard ifm.ifm_flags & IFF_LOOPBACK == 0 else { continue }
                var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
                let name = if_indextoname(UInt32(ifm.ifm_index), &nameBuf)
                    .map { String(cString: $0) } ?? ""
                if Self.isExcluded(name) { continue }
                rx &+= ifm.ifm_data.ifi_ibytes
                tx &+= ifm.ifm_data.ifi_obytes
            }
        }
        return (rx, tx)
    }

    /// Interfaces whose bytes are not distinct network traffic: AirDrop side
    /// channels (awdl/llw) chatter constantly, and tunnels/bridges/virtual
    /// links (utun = VPN, ipsec, bridge, anpi, ap, gif, stf, vmenet) carry
    /// bytes that ALSO cross the physical interface, so counting both made
    /// speeds and totals roughly double on a VPN.
    static func isExcluded(_ name: String) -> Bool {
        ["awdl", "llw", "utun", "ipsec", "bridge", "anpi", "ap", "gif", "stf", "vmenet"]
            .contains { name.hasPrefix($0) }
    }

    /// Total rx/tx bytes across real interfaces. Loopback is self-traffic, and
    /// awdl/llw (AirDrop side channels) chatter constantly — both would show
    /// phantom "network" activity, so they're excluded.
    private static func readCounters() -> (rx: UInt64, tx: UInt64)? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        var rx: UInt64 = 0, tx: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = cursor {
            cursor = ifa.pointee.ifa_next
            guard let sa = ifa.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_LINK),
                  ifa.pointee.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let dataPtr = ifa.pointee.ifa_data else { continue }
            let name = String(cString: ifa.pointee.ifa_name)
            if Self.isExcluded(name) { continue }
            let data = dataPtr.assumingMemoryBound(to: if_data.self).pointee
            rx &+= UInt64(data.ifi_ibytes)
            tx &+= UInt64(data.ifi_obytes)
        }
        return (rx, tx)
    }
}
