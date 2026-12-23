import Foundation
import XCTest
@testable import ADBreeze

final class MDNSDiscoveryTests: XCTestCase {
    private let host = "192.168.43.155"
    private let id = ADBServiceMessage.Instance(kind: .connect, name: "adb-A.B")

    private func label(_ text: String) -> [UInt8] {
        [UInt8(text.utf8.count)] + Array(text.utf8)
    }

    private func question(_ type: String) -> [UInt8] {
        label(type) + label("_tcp") + label("local") + [0, 0, 12, 0x80, 1]
    }

    func testQueriesAllAndroidTypesAndRequestsUnicast() {
        let header: [UInt8] = [0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0]
        let connect = question("_adb-tls-connect")
        let pairing = question("_adb-tls-pairing")
        let tcp = question("_adb")
        XCTAssertEqual(ADBServiceMessage.query(), Data(header + connect + pairing + tcp))
        let followUp = ADBServiceMessage.query(for: id)
        XCTAssertEqual(followUp[5], 1)
        XCTAssertEqual(Array(followUp.dropFirst(12)), label(id.name) + connect.dropLast(4) + [0, 33, 0x80, 1])
    }

    func testParsesClassicTCPReplyWithCustomPort() {
        let tcpID = ADBServiceMessage.Instance(kind: .tcp, name: "adb-TV01")
        var bytes: [UInt8] = [0, 0, 0x84, 0, 0, 1, 0, 1, 0, 0, 0, 1]
        bytes += question("_adb")
        let local = UInt8(bytes.count - 11)
        let target = label(tcpID.name) + [0xc0, 12]
        bytes += [0xc0, 12, 0, 12, 0, 1, 0, 0, 0, 10, 0, UInt8(target.count)]
        let instance = UInt8(bytes.count)
        bytes += target
        bytes += [0xc0, instance, 0, 33, 0x80, 1, 0, 0, 0, 10, 0, 16]
        // Port 5556 (0x15B4)
        bytes += [0, 0, 0, 0, 0x15, 0xB4]
        bytes += label("android") + [0xc0, local]

        let records = ADBServiceMessage.records(in: Data(bytes))
        XCTAssertEqual(records, [.pointer(tcpID, ttl: 10), .service(tcpID, port: 5556, ttl: 10)])
        var cache = ADBServiceCache()
        cache.apply(records ?? [], now: 1)
        XCTAssertEqual(cache.service(.tcp, host: host, now: 2),
                       WirelessService(name: tcpID.name, host: host, port: 5556))
        XCTAssertNil(cache.service(.connect, host: host, now: 2))
    }

    /// Echoed question, PTR answer, TXT in authority and a compressed SRV
    /// additional. The A record advertises an address on another interface.
    private func reply() -> [UInt8] {
        var bytes: [UInt8] = [0, 0, 0x84, 0, 0, 1, 0, 1, 0, 1, 0, 2]
        bytes += question("_adb-tls-connect")
        let local = UInt8(bytes.count - 11)
        let target = label(id.name) + [0xc0, 12]
        bytes += [0xc0, 12, 0, 12, 0, 1, 0, 0, 0, 10, 0, UInt8(target.count)]
        let instance = UInt8(bytes.count)
        bytes += target
        bytes += [0xc0, instance, 0, 16, 0, 1, 0, 0, 0, 10, 0, 1, 0]
        bytes += [0xc0, instance, 0, 33, 0x80, 1, 0, 0, 0, 10, 0, 16]
        bytes += [0, 0, 0, 0, 0x98, 0x59]
        let hostname = UInt8(bytes.count)
        bytes += label("android") + [0xc0, local]
        bytes += [0xc0, hostname, 0, 1, 0x80, 1, 0, 0, 0, 10, 0, 4, 10, 1, 2, 3]
        return bytes
    }

    func testLegacyResponseUsesQueriedPeerAndPreservesInstance() {
        let records = ADBServiceMessage.records(in: Data(reply()))
        XCTAssertEqual(records, [.pointer(id, ttl: 10), .service(id, port: 39001, ttl: 10)])
        var cache = ADBServiceCache()
        cache.apply(records ?? [], now: 3)
        XCTAssertEqual(cache.service(.connect, host: host, now: 4),
                       WirelessService(name: id.name, host: host, port: 39001))
        XCTAssertNil(cache.service(.pairing, host: host, now: 4))
    }

    func testRejectsMalformedAndUnrelatedMessages() {
        let bytes = reply()
        for length in 0..<bytes.count {
            XCTAssertNil(ADBServiceMessage.records(in: Data(bytes.prefix(length))))
        }
        var cycle = bytes
        cycle[12] = 0xc0
        cycle[13] = 12
        XCTAssertNil(ADBServiceMessage.records(in: Data(cycle)))
        XCTAssertNil(ADBServiceMessage.records(in: ADBServiceMessage.query()))
        var unrelated = bytes
        unrelated[13] = 88
        XCTAssertEqual(ADBServiceMessage.records(in: Data(unrelated)), [])
    }

    func testSplitRecordsRefreshAndExpireWithoutCrossingPeers() {
        var cache = ADBServiceCache()
        var otherPeer = ADBServiceCache()
        cache.apply([.pointer(id, ttl: 10)], now: 0)
        otherPeer.apply([.service(id, port: 39000, ttl: 10)], now: 0)
        XCTAssertNil(cache.service(.connect, host: host, now: 0))
        XCTAssertNil(otherPeer.service(.connect, host: "192.168.43.2", now: 0))
        XCTAssertEqual(cache.missingPorts(now: 0), [id])
        XCTAssertEqual(cache.missingPorts(now: 0.5), [])
        XCTAssertEqual(cache.missingPorts(now: 1), [id])
        let lower = ADBServiceMessage.Instance(kind: .connect, name: "adb-a.b")
        cache.apply([.service(lower, port: 39001, ttl: 3)], now: 1)
        XCTAssertEqual(cache.service(.connect, host: host, now: 2)?.name, id.name)
        XCTAssertEqual(cache.missingPorts(now: 2), [])
        cache.apply([.service(lower, port: 41003, ttl: 2)], now: 3)
        XCTAssertEqual(cache.service(.connect, host: host, now: 4)?.port, 41003)
        XCTAssertNil(cache.service(.connect, host: host, now: 5))
        cache.expire(now: 10)
        XCTAssertEqual(cache.missingPorts(now: 10), [])
    }

    func testPairingGoodbyeAndZeroPortRemoveOnlyThatService() {
        let pair = ADBServiceMessage.Instance(kind: .pairing, name: "adb-code")
        var cache = ADBServiceCache()
        let active: [ADBServiceMessage.Record] = [.pointer(pair, ttl: 120), .service(pair, port: 37001, ttl: 120)]
        cache.apply(active + [.pointer(id, ttl: 10), .service(id, port: 39001, ttl: 10)], now: 0)
        XCTAssertEqual(cache.service(.pairing, host: host, now: 1)?.port, 37001)
        XCTAssertNil(cache.service(.pairing, host: host, now: 10))
        cache.apply([.pointer(pair, ttl: 0)], now: 2)
        XCTAssertNil(cache.service(.pairing, host: host, now: 2))
        cache.apply(active, now: 3)
        cache.apply([.service(pair, port: 0, ttl: 10)], now: 4)
        XCTAssertNil(cache.service(.pairing, host: host, now: 4))
        XCTAssertEqual(cache.service(.connect, host: host, now: 4)?.port, 39001)
    }

    func testSystemBonjourWinsAndUnicastSurvivesEmptySnapshot() {
        var fallback = WirelessServices()
        fallback.insert(WirelessService(name: id.name, host: host, port: 39001), kind: .connect)
        fallback.insert(WirelessService(name: "adb-code", host: host, port: 37001), kind: .pairing)
        var system = WirelessServices()
        XCTAssertEqual(system.includingFallback(fallback), fallback)
        system.insert(WirelessService(name: id.name, host: host, port: 41001), kind: .connect)
        let merged = system.includingFallback(fallback)
        let rows = WirelessDiscovery.rows(connect: Array(merged.connect.values), pairing: merged.pairing)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.port, 41001)
        XCTAssertEqual(rows.first?.pairingPort, 37001)
        XCTAssertEqual(rows.first?.id, id.name)
        XCTAssertEqual(rows.first?.source, .bonjour)
        system.insert(WirelessService(name: id.name, host: "192.168.43.2", port: 41002), kind: .connect)
        XCTAssertEqual(system.includingFallback(fallback).connect.count, 1)
    }

    func testTLSConnectWinsOverClassicTCPOnSameHost() {
        var services = WirelessServices()
        services.insert(WirelessService(name: "adb-tv-tcp", host: host, port: 5556), kind: .tcp)
        XCTAssertTrue(services.hasConnectable)
        XCTAssertTrue(services.hasConnectable(host: host))
        XCTAssertEqual(services.connectableByHost[host]?.port, 5556)
        XCTAssertEqual(services.connectableByHost[host]?.source, .bonjourTCP)

        // When the same host also advertises TLS wireless debugging, TLS wins
        // without producing a duplicate row.
        var fallback = WirelessServices()
        fallback.insert(WirelessService(name: id.name, host: host, port: 39001), kind: .connect)
        let merged = services.includingFallback(fallback)
        XCTAssertEqual(merged.connectableByHost.count, 1)
        XCTAssertEqual(merged.connectableByHost[host]?.port, 39001)
        XCTAssertEqual(merged.connectableByHost[host]?.source, .bonjour)

        // A different host running only `_adb._tcp` stays visible alongside it.
        services.insert(WirelessService(name: "adb-box", host: "192.168.43.2", port: 5555), kind: .tcp)
        let both = services.includingFallback(fallback)
        XCTAssertEqual(both.connectableByHost.count, 2)
        XCTAssertEqual(both.connectableByHost["192.168.43.2"]?.source, .bonjourTCP)
    }

    func testDirectQueriesPreferWiFiGatewayAndStayLocal() {
        let peers = LocalNetworkProbe.serviceHosts(address: "10.42.9.2", prefixLength: 23,
            gateway: "10.42.8.155", known: [DiscoveryEndpoint(host: "10.42.9.20", port: 39201)],
            neighbours: ["10.42.8.155", "10.42.9.2", "10.42.10.1", "10.42.8.0", "10.42.9.255", "10.42.9.55"])
        XCTAssertEqual(peers, ["10.42.8.155", "10.42.9.20", "10.42.9.1", "10.42.9.55"])
        let bounded = LocalNetworkProbe.serviceHosts(address: "192.168.43.7", prefixLength: 24,
            gateway: "10.0.0.1", known: [], neighbours: (1...200).map { "192.168.43.\($0)" })
        XCTAssertEqual(bounded.count, 8)
        XCTAssertEqual(bounded.first, "192.168.43.1")
    }

    func testDelayedSweepRetriesGatewayExactlyOnceOnWideAndNarrowNetworks() {
        for gateway in ["10.42.8.155", "10.42.9.155"] {
            let hosts = LocalNetworkProbe.probeSweep(address: "10.42.9.7", prefixLength: 23, gateway: gateway)
            XCTAssertEqual(hosts.first, DiscoveryEndpoint(host: gateway, port: 5555))
            XCTAssertEqual(hosts.filter { $0.host == gateway }.count, 1)
        }
        let narrow = LocalNetworkProbe.probeSweep(address: "10.42.9.130", prefixLength: 30, gateway: "10.42.8.1")
        XCTAssertEqual(narrow.map(\.host), ["10.42.9.129"])
    }
}
