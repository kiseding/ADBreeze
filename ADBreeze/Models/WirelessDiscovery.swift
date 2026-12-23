import Foundation

/// A hotspot can have a local IPv4 address without a usable Internet route.
/// A satisfied Wi-Fi path can also be IPv6-only or still waiting for DHCP.
enum WirelessPath: Equatable, Sendable {
    case offline
    case available(address: String?)

    init(satisfied: Bool, address: String?) {
        self = satisfied || address != nil ? .available(address: address) : .offline
    }
}

struct WirelessService: Equatable, Sendable {
    let name: String
    let host: String
    let port: UInt16
}

/// System Bonjour and direct DNS-SD have independent lifetimes. Deduplicate
/// the same service on multiple interfaces before merging the two port roles.
struct WirelessServices: Equatable, Sendable {
    var connect: [String: DiscoveredDevice] = [:]
    var pairing: [String: WirelessService] = [:]
    var tcp: [String: DiscoveredDevice] = [:]

    mutating func insert(_ service: WirelessService, kind: ADBServiceKind) {
        let displayName = service.name.hasPrefix("adb-") ? String(service.name.dropFirst(4)) : service.name
        switch kind {
        case .connect:
            connect = connect.filter { $0.value.id != service.name }
            connect[service.host] = DiscoveredDevice(
                id: service.name, name: displayName,
                host: service.host, port: service.port, isPaired: false, source: .bonjour
            )
        case .pairing:
            pairing = pairing.filter { $0.value.name != service.name }
            pairing[service.host] = service
        case .tcp:
            tcp = tcp.filter { $0.value.id != service.name }
            tcp[service.host] = DiscoveredDevice(
                id: service.name, name: displayName,
                host: service.host, port: service.port, isPaired: false, source: .bonjourTCP
            )
        }
    }

    func includingFallback(_ fallback: Self) -> Self {
        var merged = self
        let ids = Set(connect.values.map(\.id))
        let names = Set(pairing.values.map(\.name))
        let tcpIDs = Set(tcp.values.map(\.id))
        for (host, device) in fallback.connect where connect[host] == nil && !ids.contains(device.id) {
            merged.connect[host] = device
        }
        for (host, service) in fallback.pairing where pairing[host] == nil && !names.contains(service.name) {
            merged.pairing[host] = service
        }
        for (host, device) in fallback.tcp where tcp[host] == nil && !tcpIDs.contains(device.id) {
            merged.tcp[host] = device
        }
        return merged
    }

    /// Connectable endpoints keyed by host. TLS wireless debugging wins over
    /// classic `_adb._tcp` when a device advertises both.
    var connectableByHost: [String: DiscoveredDevice] {
        var result = connect
        for (host, device) in tcp where result[host] == nil {
            result[host] = device
        }
        return result
    }

    var hasConnectable: Bool {
        !connect.isEmpty || !tcp.isEmpty
    }

    func hasConnectable(host: String) -> Bool {
        connect[host] != nil || tcp[host] != nil
    }
}

enum WirelessDiscovery {
    enum PairingHandoff: Equatable {
        case ready(DiscoveredDevice)
        case enterPort, invalidPort, pairingPort, identityConflict
    }

    /// A successful pairing supplies an identity and a host, but no connection port.
    /// Keep the temporary port out of the handoff even after its service disappears.
    static func afterPairing(guid: String, name: String, pairedAt: DiscoveryEndpoint,
                             connectionPort: String, nearby: [DiscoveredDevice]) -> PairingHandoff {
        func isPairing(_ endpoint: DiscoveryEndpoint) -> Bool {
            endpoint == pairedAt || nearby.contains { $0.host == endpoint.host && $0.pairingPort == endpoint.port }
        }
        if !guid.isEmpty, let live = nearby.first(where: { row in
            guard row.source == .bonjour, row.id == guid, let target = endpoint(for: row) else { return false }
            return !isPairing(target)
        }) {
            return .ready(live)
        }
        guard !nearby.contains(where: {
            $0.host == pairedAt.host && $0.source == .bonjour && $0.port != nil && $0.id != guid
        }) else { return .identityConflict }
        guard !connectionPort.isEmpty else { return .enterPort }
        guard let port = LocalizedDecimalInput.positiveUInt16(connectionPort) else { return .invalidPort }
        guard !isPairing(DiscoveryEndpoint(host: pairedAt.host, port: port)) else { return .pairingPort }
        guard !guid.isEmpty else { return .identityConflict }
        return .ready(DiscoveredDevice(id: guid, name: name.isEmpty ? pairedAt.host : name,
                                       host: pairedAt.host, port: port, isPaired: true))
    }

    /// Merge the two independently changing Bonjour snapshots by address.
    /// A pairing-only row is actionable even before the connection service starts.
    static func rows(connect: [DiscoveredDevice], pairing: [String: WirelessService]) -> [DiscoveredDevice] {
        var hosts = Set<String>()
        var rows = connect.map { device in
            var row = device
            hosts.insert(row.host)
            row.pairingPort = pairing[row.host]?.port
            if row.port == row.pairingPort { row.port = nil }
            return row
        }
        for (host, service) in pairing where !hosts.contains(host) {
            rows.append(DiscoveredDevice(
                id: "pairing:\(service.name)@\(host)", name: service.name, host: host,
                port: nil, isPaired: false, pairingPort: service.port, source: .bonjour
            ))
        }
        return rows.sorted { ($0.host, $0.id) < ($1.host, $1.id) }
    }

    static func labeled(_ rows: [DiscoveredDevice], saved: [PairedDevice]) -> [DiscoveredDevice] {
        rows.map { device in
            guard device.source == .bonjour, device.port != nil,
                  let match = saved.first(where: { $0.matches(device.id) }) else { return device }
            var row = device
            row.isPaired = !match.requiresPairing
            if !match.name.isEmpty, match.name != "Android Device" { row.name = match.name }
            return row
        }
    }

    static func endpoint(for device: DiscoveredDevice) -> DiscoveryEndpoint? {
        guard let port = device.port, port > 0, port != device.pairingPort, !device.host.isEmpty else { return nil }
        return DiscoveryEndpoint(host: device.host, port: port)
    }

    static func reconnectTarget(for saved: PairedDevice, nearby: [DiscoveredDevice]) -> DiscoveredDevice? {
        if let live = nearby.first(where: {
            $0.source == .bonjour && saved.matches($0.id) && endpoint(for: $0) != nil
        }) { return live }
        guard let port = saved.confirmedPort, !saved.lastHost.isEmpty else { return nil }
        // Hotspots often reuse the same address. Never offer a stale shortcut
        // when the advertised identity or the port's role contradicts it.
        guard !nearby.contains(where: { row in
            row.host == saved.lastHost && (row.pairingPort == port ||
                (row.source == .bonjour && row.port != nil && !saved.matches(row.id)))
        }) else { return nil }
        return DiscoveredDevice(id: saved.guid.isEmpty ? saved.id.uuidString : saved.guid,
                                name: saved.displayName, host: saved.lastHost, port: port, isPaired: true)
    }

    static func address(_ host: String, port: UInt16?) -> String {
        guard let port else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// Split a pasted endpoint immediately, but let a user finish typing the
    /// port in the address field without consuming its first digit.
    static func isBulkEdit(from previous: String, to input: String) -> Bool {
        input.count > previous.count + 1 || (!input.hasPrefix(previous) && input.count > 1 && input.count >= previous.count)
    }

    /// Accept Android's copied IP:port as well as separate host and port fields.
    static func manualEndpoint(host: String, port: String) -> DiscoveryEndpoint? {
        let text = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: { $0.isWhitespace }), !text.contains("/") else { return nil }
        var address = text
        var digits = port
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            address = String(text[text.index(after: text.startIndex)..<end])
            let suffix = text[text.index(after: end)...]
            if !suffix.isEmpty {
                guard suffix.first == ":" else { return nil }
                digits = String(suffix.dropFirst())
            }
        } else if let colon = text.firstIndex(of: ":"), colon == text.lastIndex(of: ":") {
            address = String(text[..<colon])
            digits = String(text[text.index(after: colon)...])
        }
        guard !address.isEmpty, !address.contains("["), !address.contains("]"),
              let number = LocalizedDecimalInput.positiveUInt16(digits) else { return nil }
        return DiscoveryEndpoint(host: address, port: number)
    }
}
