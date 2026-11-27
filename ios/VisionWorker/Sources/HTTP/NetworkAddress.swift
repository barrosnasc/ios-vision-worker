import Foundation
import Darwin

enum NetworkAddress {
    /// IPv4 de Wi-Fi/Ethernet; executado fora da main thread pela apresentação.
    static func localIPv4() -> String {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let first = interfaces else { return "sem rede" }
        defer { freeifaddrs(interfaces) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let entry = current.pointee
            guard let address = entry.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_INET,
                  String(cString: entry.ifa_name).hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                nil, 0, NI_NUMERICHOST
            ) == 0 { return String(cString: host) }
        }
        return "sem rede IPv4"
    }
}
