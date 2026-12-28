import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import XCTest
@testable import ADBreeze

@MainActor
final class DiscoveryTests: XCTestCase {
    func testExplicitPauseSurvivesBackgroundAndAutomaticRefresh() async {
        let store = TestStore(initialState: ConnectionFeature.State()) { ConnectionFeature() }
        await store.send(.stopDiscovery) { $0.discoveryPaused = true }
        await store.send(.setBackground(true)) { $0.discoverySuspended = true }
        await store.send(.discoveryEvent(.wifi(address: "192.0.2.7")))
        await store.send(.setBackground(false)) { $0.discoverySuspended = false }
        await store.receive(\.refreshDiscovery)
        await store.send(.startDiscovery) {
            $0.discoveryPaused = false
            $0.isScanning = true
        }
        await store.finish()
    }

    func testForegroundDiscardsOldNetworkAndRestarts() async {
        var state = ConnectionFeature.State()
        state.wifiAddress = "192.0.2.7"
        state.discoveredDevices = [DiscoveredDevice(id: "desk", name: "Desk", host: "192.0.2.1", port: 39001, isPaired: true)]
        let store = TestStore(initialState: state) { ConnectionFeature() }
        await store.send(.setBackground(true)) {
            $0.discoverySuspended = true
            $0.wifiAddress = nil
            $0.discoveredDevices = []
        }
        await store.send(.discoveryEvent(.devices(state.discoveredDevices)))
        await store.send(.setBackground(false)) { $0.discoverySuspended = false }
        await store.receive(\.refreshDiscovery)
        await store.receive(\.startDiscovery) { $0.isScanning = true }
        await store.finish()
    }

    func testPermissionDenialIgnoresQueuedReadyUntilRescan() async {
        let store = TestStore(initialState: ConnectionFeature.State()) { ConnectionFeature() }
        await store.send(.discoveryEvent(.permissionDenied)) { $0.localAccessDenied = true }
        await store.send(.discoveryEvent(.ready))
        await store.send(.startDiscovery) {
            $0.localAccessDenied = false
            $0.isScanning = true
        }
        await store.finish()
    }

    func testNewPairingSheetDoesNotReusePortOrCode() async {
        var state = PairingFeature.State()
        state.port = "37201"
        state.code = "123456"
        state.pairedDeviceName = "Old device"
        let store = TestStore(initialState: state) { PairingFeature() }
        await store.send(.prepare(host: "192.0.2.1", port: nil)) {
            $0 = PairingFeature.State()
            $0.host = "192.0.2.1"
        }
        await store.send(.setHost("192.0.2.2:37202")) {
            $0.host = "192.0.2.2"
            $0.port = "37202"
        }
    }

    func testOnlySuccessfulSessionConfirmsSavedPort() async {
        var state = ConnectionFeature.State()
        state.pairedDevices = [PairedDevice(name: "Desk", guid: "adb-guid", lastHost: "192.0.2.1")]
        let saved = LockIsolated<[PairedDevice]>([])
        let store = TestStore(initialState: state) { ConnectionFeature() } withDependencies: {
            $0.pairedDevicesClient.save = { records in saved.withValue { $0 = records } }
            $0.adbClient.getDeviceProperty = { _ in "" }
        }
        let device = DiscoveredDevice(id: "adb-guid", name: "Desk", host: "192.0.2.2", port: 39001,
                                      isPaired: true, pairingPort: 37201, source: .bonjour)
        await store.send(.connectionFinished(device, .success("ok"))) {
            $0.connectedDevice = device
            $0.connectionState = .connected
            $0.pairedDevices[0].lastHost = device.host
            $0.pairedDevices[0].lastPort = device.port
            $0.pairedDevices[0].hasConnected = true
        }
        await store.finish()
        XCTAssertEqual(saved.value.first?.confirmedPort, 39001)
    }

    func testCandidateHostsStartsAtTheGatewayAndSkipsThePhone() {
        let hosts = LocalNetworkProbe.candidateHosts(address: "192.168.43.7")

        XCTAssertEqual(hosts.first, "192.168.43.1")
        XCTAssertEqual(hosts.last, "192.168.43.254")
        XCTAssertEqual(hosts.count, 253)
        XCTAssertFalse(hosts.contains("192.168.43.7"))
        XCTAssertFalse(hosts.contains("192.168.43.0"))
        XCTAssertFalse(hosts.contains("192.168.43.255"))
    }

    func testCandidateHostsRejectsMalformedAddresses() {
        XCTAssertTrue(LocalNetworkProbe.candidateHosts(address: "").isEmpty)
        XCTAssertTrue(LocalNetworkProbe.candidateHosts(address: "192.168.43").isEmpty)
        XCTAssertTrue(LocalNetworkProbe.candidateHosts(address: "192.168.43.256").isEmpty)
        XCTAssertTrue(LocalNetworkProbe.candidateHosts(address: "192.168.43.7", limit: 0).isEmpty)
    }

    func testCandidateHostsHonoursTheLimit() {
        let hosts = LocalNetworkProbe.candidateHosts(address: "10.0.0.5", limit: 10)
        XCTAssertEqual(hosts.count, 10)
        XCTAssertEqual(hosts.first, "10.0.0.1")
        XCTAssertFalse(hosts.contains("10.0.0.5"))
    }

    func testSubnetComparison() {
        XCTAssertTrue(LocalNetworkProbe.isSameSubnet("192.168.43.7", "192.168.43.1"))
        XCTAssertFalse(LocalNetworkProbe.isSameSubnet("192.168.43.7", "10.0.0.1"))
        XCTAssertFalse(LocalNetworkProbe.isSameSubnet("192.168.43", "192.168.43.1"))
    }

    func testCandidateHostsRespectNarrowSubnetsAndWiderGatewayPrefixes() {
        let hosts = LocalNetworkProbe.candidateHosts(address: "10.42.9.130", prefixLength: 30)
        XCTAssertEqual(hosts, ["10.42.9.129"])
        XCTAssertTrue(LocalNetworkProbe.isSameSubnet("10.42.9.130", "10.42.8.2", prefixLength: 23))
        XCTAssertFalse(LocalNetworkProbe.isSameSubnet("10.42.9.130", "10.42.10.2", prefixLength: 23))
    }

    func testProbeTargetsPreferRememberedEndpoints() {
        let remembered = DiscoveryEndpoint(host: "192.168.43.1", port: 37_123)
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.7",
            gateway: nil,
            neighbours: [],
            known: [remembered],
            limit: 5
        )

        XCTAssertEqual(targets.first, remembered)
        XCTAssertEqual(targets.count, 5)
        // The same host on the default port is a different target.
        XCTAssertTrue(targets.contains(DiscoveryEndpoint(host: "192.168.43.1", port: 5_555)))
    }

    func testProbeTargetsNeverDuplicateAPort() {
        let remembered = DiscoveryEndpoint(host: "192.168.43.1", port: 5_555)
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.7",
            gateway: nil,
            neighbours: [],
            known: [remembered],
            limit: 4
        )

        XCTAssertEqual(targets.filter { $0 == remembered }.count, 1)
        XCTAssertEqual(targets.count, 4)
    }

    /// A unit that hosts the hotspot is the gateway, and DHCP does not promise
    /// it `.1`. Reading it is the whole point of `NetworkRouteTable`.
    func testProbeTargetsProbeTheRealGateway() {
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.7",
            gateway: "192.168.43.254",
            neighbours: [],
            known: [],
            limit: 4
        )

        XCTAssertEqual(targets.first, DiscoveryEndpoint(host: "192.168.43.254", port: 5_555))
    }

    func testProbeTargetsAcceptGatewayAcrossOctetBoundaryOnWiderSubnet() {
        let targets = LocalNetworkProbe.probeTargets(
            address: "10.42.9.130",
            gateway: "10.42.8.1",
            neighbours: [],
            known: [],
            limit: 1,
            prefixLength: 23
        )

        XCTAssertEqual(targets, [DiscoveryEndpoint(host: "10.42.8.1", port: 5_555)])
    }

    /// A phone hosted hotspot makes the phone itself the gateway. Probing it
    /// can never reach adbd, so it must not consume a slot.
    func testProbeTargetsSkipThePhoneAsGateway() {
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.1",
            gateway: "192.168.43.1",
            neighbours: ["192.168.43.155"],
            known: [],
            limit: 4
        )

        XCTAssertFalse(targets.contains(DiscoveryEndpoint(host: "192.168.43.1", port: 5_555)))
        XCTAssertEqual(targets.first, DiscoveryEndpoint(host: "192.168.43.155", port: 5_555))
    }

    func testProbeTargetsPreferNeighboursOverTheBlindWalk() {
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.1",
            gateway: "192.168.43.1",
            neighbours: ["192.168.43.155"],
            known: [],
            limit: 3
        )

        XCTAssertEqual(
            targets.map(\.host),
            ["192.168.43.155", "192.168.43.2", "192.168.43.3"]
        )
    }

    /// With a VPN up the default route leaves the subnet entirely. Dialling it
    /// would cost a timeout on every scan and could never reach adbd.
    func testProbeTargetsIgnoreAnOffSubnetGateway() {
        let targets = LocalNetworkProbe.probeTargets(
            address: "192.168.43.7",
            gateway: "10.8.0.1",
            neighbours: [],
            known: [],
            limit: 2
        )

        XCTAssertEqual(targets.map(\.host), ["192.168.43.1", "192.168.43.2"])
    }

    /// Values depend on the machine, so only the shape is asserted. What must
    /// hold everywhere is that neither call traps: both run on every probe, and
    /// a broken parser would crash the app rather than fail a test.
    // Reading the live routing table is deliberately not covered here:
    // `sysctl(CTL_NET, PF_ROUTE, ...)` can block the calling thread on the
    // simulator, which hangs the entire test run rather than failing it. The
    // byte-level behaviour is covered by RoutingTableTests against fixtures.

    func testProbeSweepCoversTheWholeSubnetOnTheAdbPort() {
        let sweep = LocalNetworkProbe.probeSweep(address: "192.168.43.7")

        XCTAssertEqual(sweep.count, 253)
        XCTAssertTrue(sweep.allSatisfy { $0.port == LocalNetworkProbe.adbPort })
        XCTAssertTrue(sweep.contains(DiscoveryEndpoint(host: "192.168.43.155", port: 5_555)))
        XCTAssertFalse(sweep.contains(DiscoveryEndpoint(host: "192.168.43.7", port: 5_555)))
    }

    func testProbeSweepRejectsMalformedAddresses() {
        XCTAssertTrue(LocalNetworkProbe.probeSweep(address: "").isEmpty)
        XCTAssertTrue(LocalNetworkProbe.probeSweep(address: "192.168.43").isEmpty)
    }

    func testSuccessfulConnectRemembersTheEndpoint() async {
        let remembered = LockIsolated<[DiscoveryEndpoint]>([])
        let store = TestStore(initialState: ConnectionFeature.State()) { ConnectionFeature() }
            withDependencies: {
                $0.deviceDiscoveryClient.rememberEndpoint = { endpoint in
                    remembered.withValue { $0.append(endpoint) }
                }
                $0.deviceDiscoveryClient.rememberName = { _, _ in }
                $0.adbClient.getDeviceProperty = { _ in "XR-75A80L" }
            }
        let device = DiscoveredDevice(
            id: "adb-desk",
            name: "desk",
            host: "192.168.43.1",
            port: 37_123,
            isPaired: true,
            pairingPort: nil
        )

        await store.send(.connectionFinished(device, .success("banner"))) {
            $0.connectedDevice = device
            $0.connectionState = .connected
        }
        // The reducer also asks the device for its model.
        await store.receive(\.deviceNameRemembered)

        XCTAssertEqual(remembered.value, [DiscoveryEndpoint(host: "192.168.43.1", port: 37_123)])
    }

    func testConnectionReportsTheDeviceModelForLaterScanning() async {
        let named = LockIsolated<(String, String)?>(nil)
        let store = TestStore(initialState: ConnectionFeature.State()) { ConnectionFeature() }
            withDependencies: {
                $0.deviceDiscoveryClient.rememberEndpoint = { _ in }
                $0.deviceDiscoveryClient.rememberName = { host, name in
                    named.withValue { $0 = (host, name) }
                }
                $0.adbClient.getDeviceProperty = { _ in "XR-75A80L" }
            }
        let device = DiscoveredDevice(
            id: "direct:192.168.43.155",
            name: "ADB 192.168.43.155",
            host: "192.168.43.155",
            port: 5_555,
            isPaired: false,
            pairingPort: nil,
            source: .probe
        )

        await store.send(.connectionFinished(device, .success("banner"))) {
            $0.connectedDevice = device
            $0.connectionState = .connected
        }
        await store.receive(\.deviceNameRemembered)

        XCTAssertEqual(named.value?.0, "192.168.43.155")
        XCTAssertEqual(named.value?.1, "XR-75A80L")
    }

    func testReportedModelRenamesAProbeRowButNotAnSSDPRow() async {
        var state = ConnectionFeature.State()
        state.discoveredDevices = [
            DiscoveredDevice(
                id: "direct:192.168.43.155",
                name: "ADB 192.168.43.155",
                host: "192.168.43.155",
                port: 5_555,
                isPaired: false,
                pairingPort: nil,
                source: .probe
            ),
            DiscoveredDevice(
                id: "direct:192.168.43.1",
                name: "BRAVIA 4K",
                host: "192.168.43.1",
                port: 5_555,
                isPaired: false,
                pairingPort: nil,
                source: .ssdp
            ),
        ]
        let store = TestStore(initialState: state) { ConnectionFeature() }

        await store.send(.deviceNameRemembered(host: "192.168.43.155", name: "XR-75A80L")) {
            $0.discoveredDevices[0].name = "XR-75A80L"
        }
        // SSDP already supplied a better name; this row must not change.
        await store.send(.deviceNameRemembered(host: "192.168.43.1", name: "KD-55X85J"))
    }

    func testWaitingKeepsScanningWithoutAnError() async {
        let store = TestStore(initialState: ConnectionFeature.State()) { ConnectionFeature() }

        await store.send(.discoveryEvent(.waiting("Network changed. Scanning again."))) {
            $0.isScanning = true
            $0.waitingForWifi = true
            $0.discoveryHint = "Network changed. Scanning again."
        }
    }

    func testReadyClearsTheWaitingHint() async {
        var state = ConnectionFeature.State()
        state.isScanning = true
        state.discoveryHint = "Network changed. Scanning again."
        let store = TestStore(initialState: state) { ConnectionFeature() }

        await store.send(.discoveryEvent(.ready)) {
            $0.isScanning = false
            $0.discoveryHint = nil
        }
    }

    func testConnectionLostTransitionsOutOfConnectedState() async {
        let disconnected = LockIsolated(false)
        var state = ConnectionFeature.State()
        state.connectionState = .connected
        state.connectedDevice = DiscoveredDevice(
            id: "adb-car",
            name: "Car",
            host: "192.168.43.1",
            port: 5555,
            isPaired: false,
            source: .gateway
        )
        let store = TestStore(initialState: state) { ConnectionFeature() } withDependencies: {
            $0.adbClient.disconnect = { disconnected.withValue { $0 = true } }
        }

        await store.send(.connectionLost("Connection closed by remote")) {
            $0.connectedDevice = nil
            $0.connectingTo = nil
            $0.connectionState = .error("Connection closed by remote")
            $0.errorMessage = "Connection closed by remote"
        }
        XCTAssertTrue(disconnected.value)
    }

    func testTransportLossInChildFeatureReleasesAppSession() async {
        var state = AppFeature.State()
        state.connection.connectionState = .connected
        state.connection.connectedDevice = DiscoveredDevice(
            id: "adb-car",
            name: "Car",
            host: "192.168.43.1",
            port: 5555,
            isPaired: false,
            source: .gateway
        )
        state.apps.isConnected = true
        state.files.isConnected = true
        let store = TestStore(initialState: state) { AppFeature() } withDependencies: {
            $0.adbClient.disconnect = {}
        }
        store.exhaustivity = .off
        await store.send(.apps(.installFinished(.failure(ADBError.connectionClosed))))
        await store.receive(\.connection.connectionLost) {
            $0.connection.connectedDevice = nil
            $0.connection.connectionState = .error(ADBError.connectionClosed.localizedDescription)
            $0.connection.errorMessage = ADBError.connectionClosed.localizedDescription
        }
        await store.skipReceivedActions()
        await store.finish()
        XCTAssertFalse(store.state.apps.isConnected)
        XCTAssertFalse(store.state.files.isConnected)
    }
}
