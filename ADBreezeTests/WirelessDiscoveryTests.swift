import Foundation
import XCTest
@testable import ADBreeze

final class WirelessDiscoveryTests: XCTestCase {
    func testOfflinePathAndDelayedHotspotAddress() {
        XCTAssertEqual(WirelessPath(satisfied: false, address: nil), .offline)
        XCTAssertEqual(WirelessPath(satisfied: false, address: "192.0.2.7"), .available(address: "192.0.2.7"))
        XCTAssertEqual(WirelessPath(satisfied: true, address: nil), .available(address: nil))
        XCTAssertEqual(WirelessPath(satisfied: true, address: "192.0.2.7"), .available(address: "192.0.2.7"))
    }

    private let service = WirelessService(name: "adb-code", host: "192.0.2.1", port: 37201)
    private let device = DiscoveredDevice(id: "adb-guid", name: "Pixel", host: "192.0.2.1",
                                          port: 39001, isPaired: false, source: .bonjour)

    private func handoff(_ port: String, nearby: [DiscoveredDevice] = []) -> WirelessDiscovery.PairingHandoff {
        WirelessDiscovery.afterPairing(guid: device.id, name: device.name,
            pairedAt: DiscoveryEndpoint(host: service.host, port: service.port), connectionPort: port, nearby: nearby)
    }

    func testPairingWithoutBonjourNeedsASeparateConnectionPort() {
        XCTAssertEqual(handoff(""), .enterPort)
        XCTAssertEqual(handoff("0"), .invalidPort)
        XCTAssertEqual(handoff("65536"), .invalidPort)
        XCTAssertEqual(handoff(String(service.port)), .pairingPort)
        var expected = device
        expected.isPaired = true
        expected.source = .manual
        XCTAssertEqual(handoff("３９００１"), .ready(expected))
    }

    func testPairingHandoffPrefersMatchingServiceAndRejectsAddressReuse() {
        var moved = device
        moved.host = "192.0.2.42"
        let other = DiscoveredDevice(id: "other", name: "Other", host: service.host, port: 39001,
                                     isPaired: false, source: .bonjour)
        XCTAssertEqual(handoff("39001", nearby: [other]), .identityConflict)
        XCTAssertEqual(handoff("39002", nearby: [other, moved]), .ready(moved))
    }

    func testPairingHandoffIgnoresStaleServiceAndBlocksNewPairingPort() {
        var stale = device
        stale.port = service.port
        stale.pairingPort = 37010
        XCTAssertEqual(handoff("", nearby: [stale]), .enterPort)
        XCTAssertEqual(handoff("37010", nearby: [stale]), .pairingPort)
    }

    func testOnlyPairingServiceIsVisibleButCannotConnect() {
        let rows = WirelessDiscovery.rows(connect: [], pairing: [service.host: service])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].pairingPort, service.port)
        XCTAssertNil(WirelessDiscovery.endpoint(for: rows[0]))
    }

    func testClosingPairingDialogDoesNotRemoveConnection() {
        let both = WirelessDiscovery.rows(connect: [device], pairing: [service.host: service])
        XCTAssertEqual(both.count, 1)
        XCTAssertEqual(both[0].pairingPort, service.port)
        XCTAssertEqual(WirelessDiscovery.endpoint(for: both[0])?.port, 39001)
        XCTAssertEqual(WirelessDiscovery.rows(connect: both, pairing: [:]), [device])
    }

    func testPortCollisionNeverOffersConnection() {
        var stale = device
        stale.port = service.port
        let rows = WirelessDiscovery.rows(connect: [stale], pairing: [service.host: service])
        XCTAssertNil(WirelessDiscovery.endpoint(for: rows[0]))
    }

    func testSeparateDevicesStaySeparate() {
        let other = WirelessService(name: service.name, host: "192.0.2.2", port: 40010)
        let rows = WirelessDiscovery.rows(connect: [device], pairing: [other.host: other])
        XCTAssertEqual(rows.count, 2)
        XCTAssertNil(rows[0].pairingPort)
        XCTAssertNil(rows[1].port)
    }

    func testMatchingServiceCanMoveToNewNetwork() {
        let saved = PairedDevice(name: "Desk", guid: device.id, lastHost: "198.51.100.8")
        let row = WirelessDiscovery.labeled([device], saved: [saved])[0]
        XCTAssertTrue(row.isPaired)
        XCTAssertEqual(row.name, "Desk")
        XCTAssertEqual(WirelessDiscovery.endpoint(for: row), DiscoveryEndpoint(host: device.host, port: 39001))
    }

    func testReusedAddressDoesNotInheritIdentity() {
        let saved = PairedDevice(name: "Other", guid: "different", lastHost: device.host, lastPort: device.port)
        XCTAssertEqual(WirelessDiscovery.labeled([device], saved: [saved]), [device])
        XCTAssertNil(DeviceIdentity.resolved(from: device, pairedDevices: [saved]).adbFingerprint)
    }

    func testSavedShortcutRespectsCurrentServiceAndPortRole() {
        var saved = PairedDevice(name: "Desk", guid: "other", lastHost: service.host, lastPort: service.port)
        saved.hasConnected = true
        XCTAssertEqual(WirelessDiscovery.reconnectTarget(for: saved, nearby: [])?.port, service.port)
        let pairing = WirelessDiscovery.rows(connect: [], pairing: [service.host: service])
        XCTAssertNil(WirelessDiscovery.reconnectTarget(for: saved, nearby: pairing))
        XCTAssertNil(WirelessDiscovery.reconnectTarget(for: saved, nearby: [device]))
        saved.guid = device.id
        XCTAssertEqual(WirelessDiscovery.reconnectTarget(for: saved, nearby: [device]), device)
    }

    func testClassicTCPServiceDoesNotConflictWithTLSPairingOrSavedShortcut() {
        let tcpRow = DiscoveredDevice(
            id: "adb-tcp-serial", name: "tcp-serial", host: service.host,
            port: 5555, isPaired: false, source: .bonjourTCP
        )
        // `_adb._tcp` does not carry the paired TLS GUID, so it must neither
        // trigger an identity conflict nor hijack the TLS handoff port.
        XCTAssertEqual(handoff("", nearby: [tcpRow]), .enterPort)
        var expected = device
        expected.isPaired = true
        expected.source = .manual
        XCTAssertEqual(handoff("39001", nearby: [tcpRow]), .ready(expected))

        var saved = PairedDevice(name: "Desk", guid: device.id, lastHost: service.host, lastPort: 39001)
        saved.hasConnected = true
        XCTAssertEqual(WirelessDiscovery.reconnectTarget(for: saved, nearby: [tcpRow])?.port, 39001)
    }

    func testOldPairingPortNeedsAConfirmedConnection() throws {
        let old = #"{"id":"10000000-0000-4000-8000-000000000001","name":"Desk","guid":"adb-guid","lastHost":"192.0.2.1","lastPort":37201,"requiresPairing":false}"#
        var record = try JSONDecoder().decode(PairedDevice.self, from: Data(old.utf8))
        XCTAssertNil(record.confirmedPort)
        record.lastPort = 39001
        record.hasConnected = true
        let data = try JSONEncoder().encode(record)
        record = try JSONDecoder().decode(PairedDevice.self, from: data)
        XCTAssertEqual(record.confirmedPort, 39001)
        record.requiresPairing = true
        XCTAssertNil(record.confirmedPort)
    }

    func testPastedAddressOverridesThePreviousPort() {
        XCTAssertTrue(WirelessDiscovery.isBulkEdit(from: "", to: "192.0.2.1:39001"))
        XCTAssertEqual(WirelessDiscovery.isBulkEdit(from: "192.0.2.1:", to: "192.0.2.1:3"), false)
        let parsed = WirelessDiscovery.manualEndpoint(host: " 192.0.2.1:３９００１\n", port: "5555")
        XCTAssertEqual(parsed, DiscoveryEndpoint(host: device.host, port: 39001))
        XCTAssertEqual(WirelessDiscovery.manualEndpoint(host: device.host, port: "٣٩٠٠١"), parsed)
    }

    func testIPv6AddressRoundTrip() {
        let address = WirelessDiscovery.address("fe80::1%en0", port: 39001)
        XCTAssertEqual(address, "[fe80::1%en0]:39001")
        XCTAssertEqual(WirelessDiscovery.manualEndpoint(host: address, port: "")?.host, "fe80::1%en0")
        XCTAssertEqual(WirelessDiscovery.manualEndpoint(host: "2001:db8::1", port: "39001")?.port, 39001)
    }

    func testMalformedOrMissingPortIsRejected() {
        for input in ["", ":5555", "[::1", "a b:5555", "host:0", "host:65536", "host:", "https://example.org:80"] {
            XCTAssertNil(WirelessDiscovery.manualEndpoint(host: input, port: ""))
        }
    }
}
