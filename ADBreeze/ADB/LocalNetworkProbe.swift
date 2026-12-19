import Darwin
import Foundation
import Network

/// Finds ADB endpoints without Bonjour.
///
/// Android tethering drops multicast traffic in many builds, and a car head
/// unit hosting a hotspot is one of the worst offenders. The host still accepts
/// TCP, so a direct probe recovers the device when mDNS cannot. Which address
/// to aim at depends on who runs the hotspot, and `NetworkRouteTable` supplies
/// both answers: the gateway when the unit hosts it, the ARP neighbours when
/// the phone does.
enum LocalNetworkProbe {
    /// IPv4 address of the Wi-Fi interface, e.g. `192.168.43.7`.
    static func wifiIPv4Address() -> String? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(bitPattern: pointer.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            // Wi-Fi is en0 on iOS, including when the phone joined a hotspot.
            guard let name = pointer.pointee.ifa_name,
                  String(cString: name) == "en0" else { continue }
            guard let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }

            var socketAddress = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee
            }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(
                AF_INET,
                &socketAddress.sin_addr,
                &text,
                socklen_t(INET_ADDRSTRLEN)
            ) != nil else { continue }
            return String(cString: text)
        }
        return nil
    }

    /// Prefix length assigned to the Wi-Fi interface by DHCP.
    static func wifiIPv4PrefixLength() -> Int? {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return nil }
        defer { freeifaddrs(addresses) }

        for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(bitPattern: pointer.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let name = pointer.pointee.ifa_name,
                  String(cString: name) == "en0",
                  let address = pointer.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET),
                  let mask = pointer.pointee.ifa_netmask else { continue }
            let networkMask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let bits = UInt32(bigEndian: networkMask)
            let prefix = bits.nonzeroBitCount
            guard (1...32).contains(prefix), bits == (UInt32.max << (32 - prefix)) else { continue }
            return prefix
        }
        return nil
    }

    /// Preserve the original /24 ordering and bound discovery to one /24 at most.
    ///
    /// Reads the interface netmask when possible. The /24 default matches the
    /// usual hotspot subnet while still allowing narrower or wider LANs. This
    /// is the fallback for when neither the gateway nor ARP produced a
    /// candidate; the gateway is read separately and gets an earlier probe.
    /// The phone's own address is skipped because adbd never listens there.
    static func candidateHosts(address: String, limit: Int = 254, prefixLength: Int = 24) -> [String] {
        guard let addressValue = ipv4Value(address), limit > 0, (1...32).contains(prefixLength) else { return [] }
        let mask = UInt32.max << (32 - max(prefixLength, 24))
        let network = addressValue & mask
        let broadcast = network | ~mask
        guard broadcast - network > 1 else { return [] }

        var hosts: [String] = []
        for value in (network + 1)..<broadcast where value != addressValue {
            hosts.append("\((value >> 24) & 255).\((value >> 16) & 255).\((value >> 8) & 255).\(value & 255)")
            if hosts.count == limit { break }
        }
        return hosts
    }

    /// The port `adb tcpip` uses, and what head units with network debugging
    /// enabled listen on by default.
    static let adbPort: UInt16 = 5555

    /// A Wi-Fi-specific path can still report the hotspot's gateway while the
    /// system default route belongs to cellular or a VPN.
    static func wifiGateway(path: NWPath, address: String, prefixLength: Int) -> String? {
        let gateways = path.gateways.compactMap { endpoint -> String? in
            guard case .hostPort(.ipv4(let ip), _) = endpoint else { return nil }
            return ip.rawValue.map { String($0) }.joined(separator: ".")
        }
        return gateways.first {
            $0 != address && isSameSubnet(address, $0, prefixLength: prefixLength)
        }
    }

    /// Keep the expensive BSD routing table lookup off the Bonjour callback queue.
    static func gatewayForProbe(_ preferred: String?, address: String, prefixLength: Int) -> String? {
        guard let host = preferred ?? NetworkRouteTable.defaultGatewayIPv4(), host != address,
              isSameSubnet(address, host, prefixLength: prefixLength) else { return nil }
        return host
    }

    /// Limit ongoing DNS-SD queries to the hotspot and a few likely peers.
    static func serviceHosts(address: String, prefixLength: Int, gateway: String?,
                             known: [DiscoveryEndpoint], neighbours: [String]) -> [String] {
        guard (1...30).contains(prefixLength) else { return [] }
        let mask = UInt32.max << (32 - prefixLength)
        let first = candidateHosts(address: address, limit: 1, prefixLength: prefixLength)
        var hosts: [String] = []
        for host in [gateway].compactMap({ $0 }) + known.map(\.host) + first + neighbours {
            guard host != address, !hosts.contains(host),
                  isSameSubnet(address, host, prefixLength: prefixLength),
                  let value = ipv4Value(host), (1...223).contains(value >> 24), value >> 24 != 127 else { continue }
            guard value & ~mask != 0, value & ~mask != ~mask else { continue }
            hosts.append(host)
            if hosts.count == 8 { break }
        }
        return hosts
    }

    /// Targets ordered by how likely each one is to be the head unit.
    ///
    /// The two hotspot topologies need different answers and only one of them
    /// has a shortcut:
    ///
    /// - **Unit hosts the hotspot.** The unit *is* the gateway, so one SYN to
    ///   `RTA_GATEWAY` settles it. Nothing else is needed.
    /// - **Phone hosts the hotspot.** The unit is a client with an address from
    ///   the pool, so it is not the gateway and may sit anywhere — one was
    ///   observed on `.155`. ARP is the shortcut here, and it only helps if the
    ///   two talked recently.
    ///
    /// Both shortcuts are tried before the blind neighbourhood walk, which is
    /// what makes the first pass feel instant.
    static func probeTargets(
        address: String,
        gateway: String?,
        neighbours: [String],
        known: [DiscoveryEndpoint],
        limit: Int = 16,
        prefixLength: Int = 24
    ) -> [DiscoveryEndpoint] {
        guard limit > 0 else { return [] }
        var targets: [DiscoveryEndpoint] = []
        var seen: Set<DiscoveryEndpoint> = []

        // Skips the phone itself: adbd never listens there, and on a phone
        // hosted hotspot the gateway *is* the phone.
        func append(_ host: String, port: UInt16 = adbPort) {
            guard targets.count < limit, host != address else { return }
            let endpoint = DiscoveryEndpoint(host: host, port: port)
            guard seen.insert(endpoint).inserted else { return }
            targets.append(endpoint)
        }

        // A remembered endpoint can recover a random wireless-debugging port
        // even if the device no longer advertises it. It keeps the first slot, but the
        // gateway follows immediately because it survives a subnet change and
        // a remembered address does not.
        for endpoint in known {
            guard targets.count < limit else { break }
            guard seen.insert(endpoint).inserted else { continue }
            targets.append(endpoint)
        }
        // Same-subnet only: with a VPN up, the default route points at the
        // tunnel and dialling it would be a wasted timeout on every scan.
        if let gateway, isSameSubnet(address, gateway, prefixLength: prefixLength) {
            append(gateway)
        }
        for host in neighbours {
            append(host)
        }
        for host in candidateHosts(address: address, limit: limit, prefixLength: prefixLength) {
            append(host)
        }
        return targets
    }

    /// Nearby hosts in the current interface subnet, on the ADB port.
    ///
    /// Used as the last resort when neither Bonjour, SSDP, nor the gateway
    /// neighbourhood found anything. A head unit is not required to take the
    /// first address its own DHCP server hands out — one was observed on
    /// `.155` — so the cheap pass alone is not enough.
    static func probeSweep(address: String, prefixLength: Int = 24, gateway: String? = nil) -> [DiscoveryEndpoint] {
        var hosts = candidateHosts(address: address, prefixLength: prefixLength)
        if let gateway, gateway != address, isSameSubnet(address, gateway, prefixLength: prefixLength) {
            hosts.removeAll { $0 == gateway }
            hosts.insert(gateway, at: 0)
        }
        return hosts.map {
            DiscoveryEndpoint(host: $0, port: adbPort)
        }
    }

    /// True when both addresses are valid IPv4 and share the interface prefix.
    ///
    /// Both sides must be complete addresses: a three-part string would
    /// otherwise share its first three components with anything underneath it
    /// and be reported as a match.
    static func isSameSubnet(_ address: String, _ other: String, prefixLength: Int = 24) -> Bool {
        guard (1...32).contains(prefixLength), let left = ipv4Value(address),
              let right = ipv4Value(other) else { return false }
        let mask = UInt32.max << (32 - prefixLength)
        return (left & mask) == (right & mask)
    }

    private static func ipv4Value(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let octet = UInt8(part) else { return nil }
            value = (value << 8) | UInt32(octet)
        }
        return value
    }

    /// Opens a TCP connection and reports whether the port accepted it.
    static func isReachable(host: String, port: UInt16, timeout: TimeInterval) async -> Bool {
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else { return false }
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .wifi
        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: endpointPort,
            using: parameters
        )

        return await withCheckedContinuation { continuation in
            // `stateUpdateHandler` and the timeout fire off this call stack on
            // different queues, so the first outcome wins. The gate owns the
            // flag instead of a captured local variable, which keeps it
            // `Sendable` and keeps `NSLock` out of an async context.
            let gate = ProbeGate(connection: connection, continuation: continuation)

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    gate.settle(true)
                case .failed, .cancelled:
                    gate.settle(false)
                default:
                    // `.waiting` means the route is still being resolved; keep
                    // waiting until the timeout decides.
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                gate.settle(false)
            }
        }
    }

    private static let queue = DispatchQueue(label: "com.iadb.probe", attributes: .concurrent)
}

/// Resolves one reachability probe exactly once.
private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private let connection: NWConnection
    private let continuation: CheckedContinuation<Bool, Never>

    init(connection: NWConnection, continuation: CheckedContinuation<Bool, Never>) {
        self.connection = connection
        self.continuation = continuation
    }

    func settle(_ value: Bool) {
        lock.lock()
        let previous = settled
        settled = true
        lock.unlock()
        guard !previous else { return }
        connection.cancel()
        continuation.resume(returning: value)
    }
}
