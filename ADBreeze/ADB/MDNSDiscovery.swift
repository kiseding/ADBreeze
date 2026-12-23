import Foundation

enum ADBServiceKind: String, CaseIterable, Sendable {
    case connect = "_adb-tls-connect._tcp"
    case pairing = "_adb-tls-pairing._tcp"
    case tcp = "_adb._tcp"

    var labels: [String] { rawValue.split(separator: ".").map(String.init) + ["local"] }
}

/// A legacy unicast mDNS query goes directly to one Wi-Fi peer. Its reply
/// returns to our ephemeral UDP port even when multicast browsing is filtered.
enum ADBServiceMessage {
    struct Instance: Hashable {
        let kind: ADBServiceKind
        let name: String
    }

    enum Record: Equatable {
        case pointer(Instance, ttl: UInt32)
        case service(Instance, port: UInt16, ttl: UInt32)
    }

    static func query(for instance: Instance? = nil) -> Data {
        let kinds = instance.map { [$0.kind] } ?? ADBServiceKind.allCases
        var bytes: [UInt8] = [0, 0, 0, 0, 0, UInt8(kinds.count), 0, 0, 0, 0, 0, 0]
        for kind in kinds {
            let labels = (instance.map { [$0.name] } ?? []) + kind.labels
            for label in labels {
                guard (1...63).contains(label.utf8.count) else { return Data() }
                bytes.append(UInt8(label.utf8.count))
                bytes.append(contentsOf: label.utf8)
            }
            // PTR for browsing, SRV for a missing port. Class IN with QU set.
            bytes += [0, 0, instance == nil ? 12 : 33, 0x80, 1]
        }
        return Data(bytes)
    }

    static func records(in data: Data) -> [Record]? {
        guard (12...9000).contains(data.count) else { return nil }
        let bytes = Array(data)
        func word(_ index: Int) -> UInt16 {
            UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
        }
        guard word(0) == 0, word(2) & 0xf80f == 0x8000 else { return nil }

        // Keep labels separate. Android instance names can contain literal dots.
        func instance(_ labels: [String]) -> Instance? {
            guard labels.count == 4, !labels[0].contains("\0") else { return nil }
            let type = labels.dropFirst().map { $0.lowercased() }
            guard let kind = ADBServiceKind.allCases.first(where: { $0.labels == type }) else { return nil }
            return Instance(kind: kind, name: labels[0])
        }

        var offset = 12
        for _ in 0..<Int(word(4)) {
            guard name(bytes, at: &offset) != nil, offset + 4 <= bytes.count else { return nil }
            offset += 4
        }

        var result: [Record] = []
        let count = Int(word(6)) + Int(word(8)) + Int(word(10))
        for _ in 0..<count {
            guard let owner = name(bytes, at: &offset), offset + 10 <= bytes.count else { return nil }
            let type = word(offset)
            let internet = word(offset + 2) & 0x7fff == 1
            let ttl = UInt32(word(offset + 4)) << 16 | UInt32(word(offset + 6))
            let length = Int(word(offset + 8))
            offset += 10
            let end = offset + length
            guard end <= bytes.count else { return nil }
            defer { offset = end }
            guard internet else { continue }

            if type == 12 {
                guard let target = name(bytes, at: &offset), offset == end else { return nil }
                if let id = instance(target), owner.map({ $0.lowercased() }) == id.kind.labels {
                    result.append(.pointer(id, ttl: ttl))
                }
            } else if type == 33, let id = instance(owner) {
                guard length >= 7 else { return nil }
                let port = word(offset + 4)
                offset += 6
                guard let target = name(bytes, at: &offset), offset == end else { return nil }
                // Only use the queried peer as the endpoint. A dual-band host
                // can include A records for another, unreachable interface.
                let available = target.count >= 2 && target.last?.lowercased() == "local"
                result.append(.service(id, port: available ? port : 0, ttl: ttl))
            }
        }
        return result
    }

    /// A compression pointer terminates the encoded name. Follow only backward
    /// references and bound both the expanded name and pointer chain.
    private static func name(_ bytes: [UInt8], at offset: inout Int) -> [String]? {
        var cursor = offset
        var limit = bytes.count
        var labels: [String] = []
        var remaining = 255
        var jumps = 0
        while cursor < limit {
            let size = Int(bytes[cursor])
            if size == 0 {
                if jumps == 0 { offset = cursor + 1 }
                return labels
            }
            if size & 0xc0 == 0xc0 {
                guard cursor + 1 < limit, jumps < 32 else { return nil }
                let pointer = (size & 0x3f) << 8 | Int(bytes[cursor + 1])
                guard pointer >= 12, pointer < cursor else { return nil }
                if jumps == 0 { offset = cursor + 2 }
                jumps += 1
                limit = cursor
                cursor = pointer
                continue
            }
            let next = cursor + size + 1
            remaining -= size + 1
            guard size <= 63, next <= limit, remaining > 0,
                  let label = String(bytes: bytes[(cursor + 1)..<next], encoding: .utf8) else { return nil }
            labels.append(label)
            cursor = next
        }
        return nil
    }
}

/// Each peer owns its records. A PTR and an SRV from different responders
/// must never combine into a connection or pairing endpoint.
struct ADBServiceCache {
    typealias Instance = ADBServiceMessage.Instance
    private struct Entry {
        var id: Instance
        var pointerExpiry: TimeInterval = 0
        var serviceExpiry: TimeInterval = 0
        var port: UInt16 = 0
        var lastQuery: TimeInterval = -.infinity
    }
    private var entries: [Instance: Entry] = [:]

    mutating func apply(_ records: [ADBServiceMessage.Record], now: TimeInterval) {
        expire(now: now)
        for record in records {
            let id: Instance
            switch record {
            case .pointer(let instance, _), .service(let instance, _, _): id = instance
            }
            let key = Instance(kind: id.kind, name: id.name.lowercased())
            guard entries[key] != nil || entries.count < 8 else { continue }
            var entry = entries[key] ?? Entry(id: id)
            // Legacy replies normally have a ten-second TTL. Bound stale
            // pairing dialogs even on responders that send multicast TTLs.
            switch record {
            case .pointer(_, let ttl):
                if ttl == 0 { entries[key] = nil; continue }
                entry.id = id
                entry.pointerExpiry = now + Double(min(ttl, 10))
            case .service(_, let port, let ttl):
                if ttl == 0 || port == 0 { entries[key] = nil; continue }
                entry.port = port
                entry.serviceExpiry = now + Double(min(ttl, 10))
            }
            entries[key] = entry
        }
    }

    mutating func expire(now: TimeInterval) {
        entries = entries.filter { max($0.value.pointerExpiry, $0.value.serviceExpiry) > now }
    }

    mutating func missingPorts(now: TimeInterval) -> [Instance] {
        var missing: [Instance] = []
        for (key, entry) in entries where entry.pointerExpiry > now && entry.serviceExpiry <= now
            && now - entry.lastQuery >= 1 {
            entries[key]?.lastQuery = now
            missing.append(entry.id)
        }
        return missing
    }

    func service(_ kind: ADBServiceKind, host: String, now: TimeInterval) -> WirelessService? {
        let live = entries.values.filter {
            $0.id.kind == kind && min($0.pointerExpiry, $0.serviceExpiry) > now
        }
        guard let entry = live.max(by: { $0.serviceExpiry < $1.serviceExpiry }) else { return nil }
        return WirelessService(name: entry.id.name, host: host, port: entry.port)
    }
}
