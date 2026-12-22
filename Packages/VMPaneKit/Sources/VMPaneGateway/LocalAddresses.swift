import Darwin
import Foundation

/// This Mac's IPv4 addresses a phone may reach it at: its networks' and its VPNs' (Tailscale's among them).
enum LocalAddresses {
    static func current() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var found: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(bitPattern: entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0, let address = entry.pointee.ifa_addr,
                address.pointee.sa_family == UInt8(AF_INET), isReachable(String(cString: entry.pointee.ifa_name))
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            guard let text = String(bytes: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), encoding: .utf8) else { continue }
            if !text.hasPrefix("169.254."), !found.contains(text) { found.append(text) }
        }
        return found
    }

    /// Ethernet, Wi-Fi and VPNs; not the bridges VMs are behind.
    static func isReachable(_ interface: String) -> Bool {
        ["en", "utun", "ipsec", "ppp", "tailscale"].contains { interface.hasPrefix($0) }
    }
}
