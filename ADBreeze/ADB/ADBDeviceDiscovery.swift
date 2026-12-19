import Foundation
import Network

final class ADBDeviceDiscovery: @unchecked Sendable {
    private typealias BrowserKind = ADBServiceKind

    private var connectBrowser: NWBrowser?
    private var pairingBrowser: NWBrowser?
    private var unicastBrowser: UnicastServiceBrowser?
    private var unicastGeneration: UUID?
    private var pathMonitor: NWPathMonitor?
    private var probeTask: Task<Void, Never>?
    private var gatewayTask: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var verifyTask: Task<Void, Never>?
    private var ssdpTask: Task<Void, Never>?
    private var sweepTask: Task<Void, Never>?

    private let queue = DispatchQueue(label: "com.iadb.discovery")
    private var resolvers: [BrowserKind: [String: BonjourResolver]] = [:]

    private var bonjour = WirelessServices()
    private var unicast = WirelessServices()
    /// Hosts found by a direct TCP probe, with the channel that found them.
    private var directEndpoints: [String: ProbeRecord] = [:]
    /// SSDP responders by host. Holds the marketing name of the device, which
    /// mDNS never provides.
    private var ssdpServices: [String: SSDPService] = [:]
    /// Endpoints that connected before, newest first.
    private var knownEndpoints: [DiscoveryEndpoint] = []

    private let stateLock = NSLock()

    /// `NSLock.lock()` is `noasync`, so calling it directly from an async
    /// method warns and breaks in the Swift 6 language mode. Every critical
    /// section here is fully synchronous and never awaits while holding the
    /// lock, which these helpers keep explicit.
    @inline(__always)
    private func acquireState() { stateLock.lock() }

    @inline(__always)
    private func releaseState() { stateLock.unlock() }
    private var activeContinuation: AsyncStream<DeviceDiscoveryEvent>.Continuation?
    private var activeRunID: UUID?
    private var readyBrowsers: Set<BrowserKind> = []
    private var lastPathSignature: WirelessPath?
    private var wifiGateway: String?
    private var wifiPrefix = 24
    private let lifecycleLock = NSLock()
    private var restartAttempts = 0

    func start(context: DiscoveryContext) -> AsyncStream<DeviceDiscoveryEvent> {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !Task.isCancelled else { return AsyncStream { $0.finish() } }
        stop(runID: nil)

        let known = Self.mergedKnownEndpoints(context.knownEndpoints, Self.loadRememberedEndpoints())

        return AsyncStream { [weak self] continuation in
            guard let self else { continuation.finish(); return }
            let runID = UUID()
            let knownNames = Self.loadKnownNames()
            self.acquireState()
            self.activeRunID = runID
            self.knownEndpoints = known
            self.knownNames = knownNames
            self.activeContinuation = continuation
            self.bonjour = WirelessServices()
            self.directEndpoints.removeAll()
            self.ssdpServices.removeAll()
            self.readyBrowsers.removeAll()
            self.lastPathSignature = nil
            self.restartAttempts = 0
            self.releaseState()

            continuation.onTermination = { [weak self] _ in
                self?.stop(runID: runID)
            }
            self.startPathMonitor(runID: runID)
        }
    }

    func stop() {
        lifecycleLock.withLock { stop(runID: nil) }
    }

    private func stop(runID: UUID?) {
        acquireState()
        if let runID, activeRunID != runID {
            releaseState()
            return
        }
        activeRunID = nil
        let continuation = activeContinuation
        activeContinuation = nil
        let pending = resolvers.values.flatMap { $0.values }
        resolvers.removeAll()
        readyBrowsers.removeAll()
        let connectBrowser = connectBrowser
        let pairingBrowser = pairingBrowser
        let unicastBrowser = unicastBrowser
        let monitor = pathMonitor
        let probe = probeTask
        let gateway = gatewayTask
        let restart = restartTask
        let verify = verifyTask
        let ssdp = ssdpTask
        let sweep = sweepTask
        self.connectBrowser = nil
        self.pairingBrowser = nil
        self.unicastBrowser = nil
        unicastGeneration = nil
        unicast = WirelessServices()
        wifiGateway = nil
        wifiPrefix = 24
        pathMonitor = nil
        probeTask = nil
        gatewayTask = nil
        restartTask = nil
        verifyTask = nil
        ssdpTask = nil
        sweepTask = nil
        ssdpServices.removeAll()
        lastPathSignature = nil
        releaseState()

        connectBrowser?.cancel()
        pairingBrowser?.cancel()
        unicastBrowser?.cancel()
        monitor?.cancel()
        pending.forEach { $0.cancel() }
        continuation?.finish()
        probe?.cancel()
        gateway?.cancel()
        restart?.cancel()
        verify?.cancel()
        ssdp?.cancel()
        sweep?.cancel()
    }

    // MARK: - Known endpoints

    /// Stores an endpoint that just worked, so the next run probes it before
    /// falling back to the gateway guesswork. Written through to disk because
    /// the wireless-debugging port is random and would otherwise be lost on
    /// relaunch.
    func remember(endpoint: DiscoveryEndpoint) {
        let stored = Self.mergedKnownEndpoints([endpoint], Self.loadRememberedEndpoints())
        Self.saveRememberedEndpoints(stored)

        acquireState()
        knownEndpoints = stored
        releaseState()
    }

    private static let rememberedKey = "iadb.discovery.knownEndpoints"
    private static let rememberedLimit = 5
    private static let namesKey = "iadb.discovery.deviceNames"
    private static let namesLimit = 10

    /// Host → marketing name, learned the first time the device connected.
    private var knownNames: [String: String] = [:]

    /// Caches the name a device reported over ADB so the next scan can label it
    /// before connecting. Keyed by host because that is all a probe has.
    func remember(name: String, forHost host: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !host.isEmpty else { return }

        acquireState()
        knownNames[host] = trimmed
        let snapshot = knownNames
        releaseState()

        UserDefaults.standard.set(snapshot, forKey: Self.namesKey)
    }

    private static func loadKnownNames() -> [String: String] {
        guard let names = UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String] else {
            return [:]
        }
        // Bounded so a long history of one-off networks cannot grow forever.
        return names.count > namesLimit
            ? Dictionary(uniqueKeysWithValues: Array(names).prefix(namesLimit).map { ($0.key, $0.value) })
            : names
    }

    private static func mergedKnownEndpoints(
        _ first: [DiscoveryEndpoint],
        _ second: [DiscoveryEndpoint]
    ) -> [DiscoveryEndpoint] {
        var result: [DiscoveryEndpoint] = []
        for endpoint in first + second {
            guard !result.contains(endpoint) else { continue }
            result.append(endpoint)
            if result.count == rememberedLimit { break }
        }
        return result
    }

    private static func loadRememberedEndpoints() -> [DiscoveryEndpoint] {
        guard let data = UserDefaults.standard.data(forKey: rememberedKey),
              let endpoints = try? JSONDecoder().decode([DiscoveryEndpoint].self, from: data) else {
            return []
        }
        return endpoints
    }

    private static func saveRememberedEndpoints(_ endpoints: [DiscoveryEndpoint]) {
        guard let data = try? JSONEncoder().encode(endpoints) else { return }
        UserDefaults.standard.set(data, forKey: rememberedKey)
    }

    // MARK: - Browsers

    private func startBrowsers(runID: UUID) {
        let params = NWParameters()
        params.requiredInterfaceType = .wifi

        let connectBrowser = NWBrowser(
            for: .bonjour(type: BrowserKind.connect.rawValue, domain: "local."),
            using: params
        )
        connectBrowser.browseResultsChangedHandler = { [weak self, weak connectBrowser] results, _ in
            guard let connectBrowser, self?.isCurrent(connectBrowser, kind: .connect, runID: runID) == true else { return }
            self?.resolveServices(results: results, kind: .connect, runID: runID)
        }
        connectBrowser.stateUpdateHandler = { [weak self, weak connectBrowser] state in
            guard let connectBrowser, self?.isCurrent(connectBrowser, kind: .connect, runID: runID) == true else { return }
            self?.handleBrowserState(state, kind: .connect, runID: runID)
        }

        let pairingBrowser = NWBrowser(
            for: .bonjour(type: BrowserKind.pairing.rawValue, domain: "local."),
            using: params
        )
        pairingBrowser.browseResultsChangedHandler = { [weak self, weak pairingBrowser] results, _ in
            guard let pairingBrowser, self?.isCurrent(pairingBrowser, kind: .pairing, runID: runID) == true else { return }
            self?.resolveServices(results: results, kind: .pairing, runID: runID)
        }
        pairingBrowser.stateUpdateHandler = { [weak self, weak pairingBrowser] state in
            guard let pairingBrowser, self?.isCurrent(pairingBrowser, kind: .pairing, runID: runID) == true else { return }
            self?.handleBrowserState(state, kind: .pairing, runID: runID)
        }

        acquireState()
        guard activeRunID == runID, lastPathSignature != .offline else {
            releaseState()
            connectBrowser.cancel()
            pairingBrowser.cancel()
            return
        }
        self.connectBrowser = connectBrowser
        self.pairingBrowser = pairingBrowser
        releaseState()

        connectBrowser.start(queue: queue)
        pairingBrowser.start(queue: queue)
    }

    private func isCurrent(_ browser: NWBrowser, kind: BrowserKind, runID: UUID) -> Bool {
        stateLock.withLock {
            activeRunID == runID && browser === (kind == .connect ? connectBrowser : pairingBrowser)
        }
    }

    /// Rebuilds both browsers. Bonjour browsing does not reliably pick up
    /// services published before the phone joined a network, and a browser
    /// stuck in `.waiting` never recovers on its own, so a network change
    /// always starts from scratch.
    private func restartBrowsers(runID: UUID, networkChanged: Bool = false) {
        acquireState()
        guard activeRunID == runID else {
            releaseState()
            return
        }
        let oldConnect = connectBrowser
        let oldPairing = pairingBrowser
        let pending = resolvers.values.flatMap { $0.values }
        resolvers.removeAll()
        restartTask?.cancel()
        restartTask = nil
        connectBrowser = nil
        pairingBrowser = nil
        readyBrowsers.removeAll()
        bonjour = WirelessServices()
        if networkChanged {
            unicastBrowser?.cancel()
            unicastBrowser = nil
            unicastGeneration = nil
            unicast = WirelessServices()
            probeTask?.cancel()
            gatewayTask?.cancel()
            ssdpTask?.cancel()
            sweepTask?.cancel()
            restartAttempts = 0
            directEndpoints.removeAll()
            ssdpServices.removeAll()
        }
        let offline = lastPathSignature == .offline
        let devices = mergedDevicesLocked()
        let continuation = activeContinuation
        releaseState()

        oldConnect?.cancel()
        oldPairing?.cancel()
        pending.forEach { $0.cancel() }
        continuation?.yield(.devices(devices))
        if !offline { startBrowsers(runID: runID) }
    }

    private func scheduleBrowserRestart(runID: UUID) {
        acquireState()
        defer { releaseState() }
        guard activeRunID == runID, restartTask == nil else { return }
        let delay = min(30, 2 << min(restartAttempts, 4))
        restartAttempts += 1
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.queue.async { [weak self] in
                guard let self, self.stateLock.withLock({
                    self.activeRunID == runID && self.restartTask != nil && self.readyBrowsers.count < 2
                }) else { return }
                self.restartBrowsers(runID: runID)
            }
        }
    }

    private func handleBrowserState(_ state: NWBrowser.State, kind: BrowserKind, runID: UUID) {
        switch state {
        case .ready:
            acquireState()
            guard activeRunID == runID else {
                releaseState()
                return
            }
            readyBrowsers.insert(kind)
            let allReady = readyBrowsers.count == 2
            if allReady {
                restartTask?.cancel()
                restartTask = nil
                restartAttempts = 0
            }
            let continuation = activeContinuation
            releaseState()
            if allReady {
                continuation?.yield(.ready)
            }

        case .waiting(let error):
            if Self.isPermissionDenied(error) {
                yield(.permissionDenied, runID: runID)
                return
            }
            // Transient: the interface is down or still being configured. Keep
            // the browsers alive and tell the UI we are waiting rather than
            // painting a permanent error the user cannot act on.
            acquireState()
            guard activeRunID == runID else {
                releaseState()
                return
            }
            readyBrowsers.remove(kind)
            let nothingReady = readyBrowsers.isEmpty
            let continuation = activeContinuation
            releaseState()
            if nothingReady {
                continuation?.yield(.waiting(String(localized: "Waiting for the Wi-Fi network. Discovery resumes automatically.")))
            }
            scheduleBrowserRestart(runID: runID)

        case .failed(let error):
            if Self.isPermissionDenied(error) {
                yield(.permissionDenied, runID: runID)
                return
            }
            acquireState()
            guard activeRunID == runID else {
                releaseState()
                return
            }
            readyBrowsers.remove(kind)
            let continuation = activeContinuation
            releaseState()
            continuation?.yield(.failure(Self.discoveryMessage(for: error)))
            scheduleBrowserRestart(runID: runID)

        case .setup, .cancelled:
            break

        @unknown default:
            yield(
                .failure(String(localized: "Device discovery stopped unexpectedly. Tap Rescan to try again.")),
                runID: runID
            )
        }
    }

    private static func isPermissionDenied(_ error: NWError) -> Bool {
        if case .posix(let code) = error, code == .EPERM || code == .EACCES { return true }
        // kDNSServiceErr_PolicyDenied is commonly delivered as .waiting on iOS.
        if case .dns(let code) = error, code == -65570 { return true }
        return false
    }

    private static func discoveryMessage(for error: NWError) -> String {
        return String(
            localized: "Wireless debugging discovery is unavailable: \(error.localizedDescription). Check Wi-Fi and Local Network access, then tap Rescan."
        )
    }

    private func yield(_ event: DeviceDiscoveryEvent, runID: UUID) {
        acquireState()
        let continuation = activeRunID == runID ? activeContinuation : nil
        releaseState()
        continuation?.yield(event)
    }

    // MARK: - Path monitoring

    private func startPathMonitor(runID: UUID) {
        // A hotspot without Internet can coexist with a cellular default route.
        let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
        monitor.pathUpdateHandler = { [weak self] path in
            self?.handlePathUpdate(path, runID: runID)
        }

        acquireState()
        guard activeRunID == runID else {
            releaseState()
            monitor.cancel()
            return
        }
        pathMonitor = monitor
        releaseState()
        monitor.start(queue: queue)
    }

    private func handlePathUpdate(_ path: NWPath, runID: UUID, verifying: Bool = false) {
        // A local-only Wi-Fi link can have an address without a default route.
        let address = LocalNetworkProbe.wifiIPv4Address()
        let signature = WirelessPath(satisfied: path.status == .satisfied, address: address)
        guard signature != .offline else {
            acquireState()
            guard activeRunID == runID else {
                releaseState()
                return
            }
            let wasOffline = lastPathSignature == .offline
            lastPathSignature = .offline
            wifiGateway = nil
            wifiPrefix = 24
            let continuation = activeContinuation
            releaseState()
            if !verifying { schedulePathVerification(runID: runID) }
            guard !wasOffline else { return }
            restartBrowsers(runID: runID, networkChanged: true)
            continuation?.yield(.wifi(address: nil))
            continuation?.yield(.waiting(String(localized: "Waiting for the Wi-Fi network. Discovery resumes automatically.")))
            return
        }

        // Interface names do not change when the phone hops from home Wi-Fi to
        // a head unit hotspot — the address does. That is the signal that the
        // browsers have to start over.
        let prefix = LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
        let gateway = address.flatMap { LocalNetworkProbe.wifiGateway(path: path, address: $0, prefixLength: prefix) }
        acquireState()
        guard activeRunID == runID else {
            releaseState()
            return
        }
        let previous = lastPathSignature
        let changed = previous != signature || gateway != wifiGateway || prefix != wifiPrefix
        lastPathSignature = signature
        wifiGateway = gateway
        wifiPrefix = prefix
        let known = knownEndpoints
        releaseState()
        // Even if the address is unchanged right now, DHCP may still be settling.
        if !verifying { schedulePathVerification(runID: runID) }
        guard changed else { return }
        yield(.wifi(address: address), runID: runID)
        if previous == nil {
            startBrowsers(runID: runID)
        } else {
            yield(.networkChanged, runID: runID)
            restartBrowsers(runID: runID, networkChanged: true)
        }
        guard let address else { return }
        let generation = UUID()
        stateLock.withLock { if activeRunID == runID { unicastGeneration = generation } }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let router = LocalNetworkProbe.gatewayForProbe(gateway, address: address, prefixLength: prefix)
            let hosts = LocalNetworkProbe.serviceHosts(
                address: address, prefixLength: prefix, gateway: router, known: known,
                neighbours: NetworkRouteTable.neighbourIPv4Addresses()
            )
            self?.queue.async { [weak self] in
                self?.startUnicast(hosts: hosts, runID: runID, generation: generation)
            }
        }
        scheduleGatewayProbe(runID: runID, delay: 0.1)
        scheduleSSDP(runID: runID, delay: 0.2)
        scheduleDirectProbe(runID: runID, delay: 0.6)
        scheduleSweep(runID: runID, delay: 6)
    }

    /// Hotspot DHCP can finish several seconds after the last Wi-Fi path event.
    private func schedulePathVerification(runID: UUID) {
        acquireState()
        defer { releaseState() }
        guard activeRunID == runID else { return }
        verifyTask?.cancel()
        verifyTask = Task { [weak self] in
            for delay in [1, 2, 4, 8, 15] {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                self?.queue.async { [weak self] in
                    guard let self, let monitor = self.stateLock.withLock({ self.pathMonitor }) else { return }
                    self.handlePathUpdate(monitor.currentPath, runID: runID, verifying: true)
                }
            }
        }
    }

    private func startUnicast(hosts: [String], runID: UUID, generation: UUID) {
        guard !hosts.isEmpty else { return }
        let browser = UnicastServiceBrowser(queue: queue, hosts: hosts) { [weak self] sender, services in
            guard let self else { return }
            self.acquireState()
            guard self.activeRunID == runID, self.unicastBrowser === sender else {
                self.releaseState()
                return
            }
            self.unicast = services
            let devices = self.mergedDevicesLocked()
            let continuation = self.activeContinuation
            self.releaseState()
            continuation?.yield(.devices(devices))
        }
        stateLock.withLock {
            guard activeRunID == runID, unicastGeneration == generation else { return }
            unicastBrowser = browser
            browser.start()
        }
    }

    // MARK: - SSDP

    private func scheduleSSDP(runID: UUID, delay: TimeInterval) {
        acquireState()
        ssdpTask?.cancel()
        releaseState()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.probeSSDP(runID: runID)
        }

        acquireState()
        ssdpTask = task
        releaseState()
    }

    /// Asks every host on the subnet to identify itself over SSDP.
    ///
    /// The reply is a unicast datagram and may include a marketing name.
    private func probeSSDP(runID: UUID) async {
        guard let address = LocalNetworkProbe.wifiIPv4Address() else { return }
        let hosts = LocalNetworkProbe.candidateHosts(
            address: address,
            limit: 254,
            prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
        )
        guard !hosts.isEmpty else { return }

        // `MX: 2` is the ceiling a device may wait before answering, so the
        // collection window has to outlast it.
        let responders = await SSDPDiscovery.search(hosts: hosts, timeout: 2.5)
        guard !responders.isEmpty, !Task.isCancelled else { return }

        acquireState()
        guard activeRunID == runID else {
            releaseState()
            return
        }
        let known = knownEndpoints
        releaseState()

        // A media renderer that does not run adbd is noise in a list of ADB
        // endpoints. Keep a responder only when it answers on the ADB port, or
        // when a port from an earlier session is already remembered for it.
        // This runs before the description fetch so TVs never cost an HTTP
        // round trip.
        let accepted = await withTaskGroup(of: SSDPService?.self) { group -> [SSDPService] in
            for service in responders {
                group.addTask {
                    if known.contains(where: { $0.host == service.host }) {
                        return service
                    }
                    let open = await LocalNetworkProbe.isReachable(
                        host: service.host,
                        port: LocalNetworkProbe.adbPort,
                        timeout: 1
                    )
                    return open ? service : nil
                }
            }
            var result: [SSDPService] = []
            for await service in group {
                if let service { result.append(service) }
            }
            return result
        }

        guard !accepted.isEmpty, !Task.isCancelled else { return }

        // Now that the list is short, pay for the names.
        let described = await SSDPDiscovery.describeAll(accepted, timeout: 2)
        guard !Task.isCancelled else { return }

        for service in described {
            adopt(ssdp: service, known: known, runID: runID)
        }
    }

    private func adopt(ssdp service: SSDPService, known: [DiscoveryEndpoint], runID: UUID) {
        acquireState()
        guard activeRunID == runID, !Task.isCancelled, lastPathSignature != .offline else {
            releaseState()
            return
        }

        let remembered = known.first { $0.host == service.host }
        // A remembered port beats the default: wireless debugging assigns a
        // random one, and a 5555 probe only finds the `adb tcpip` case.
        let port = remembered?.port ?? LocalNetworkProbe.adbPort

        // A probe can outlive the network it started on.
        if remembered == nil,
           let address = LocalNetworkProbe.wifiIPv4Address(),
           !LocalNetworkProbe.isSameSubnet(address, service.host, prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24) {
            releaseState()
            return
        }

        ssdpServices[service.host] = service
        if bonjour.connect[service.host] == nil && unicast.connect[service.host] == nil {
            directEndpoints[service.host] = ProbeRecord(port: port, source: .ssdp)
        }
        releaseState()
        publishLatest(runID: runID)
    }

    // MARK: - Direct probe

    private func scheduleSweep(runID: UUID, delay: TimeInterval) {
        acquireState()
        sweepTask?.cancel()
        releaseState()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.sweepSubnet(runID: runID)
        }

        acquireState()
        sweepTask = task
        releaseState()
    }

    private func scheduleGatewayProbe(runID: UUID, delay: TimeInterval) {
        acquireState()
        gatewayTask?.cancel()
        releaseState()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.probeGateway(runID: runID)
        }

        acquireState()
        gatewayTask = task
        releaseState()
    }

    /// Dials the default gateway before anything else does any work.
    ///
    /// Exactly one SYN, sent a fraction of a second into the run. When the head
    /// unit hosts the hotspot it *is* the gateway, so this is both the cheapest
    /// and the most likely step in the whole chain — and unlike mDNS or SSDP it
    /// does not need the device to announce anything. Reading the address
    /// instead of assuming `.1` is what makes it work on a unit that picked
    /// something else.
    private func probeGateway(runID: UUID) async {
        guard !hasAnyDevice(runID: runID) else { return }
        guard let address = LocalNetworkProbe.wifiIPv4Address(),
              let gateway = LocalNetworkProbe.gatewayForProbe(
                stateLock.withLock { wifiGateway }, address: address,
                prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
              ) else { return }

        guard await LocalNetworkProbe.isReachable(
            host: gateway,
            port: LocalNetworkProbe.adbPort,
            timeout: 1
        ), !Task.isCancelled else { return }

        adopt(
            endpoint: DiscoveryEndpoint(host: gateway, port: LocalNetworkProbe.adbPort),
            runID: runID,
            source: .gateway
        )
    }

    private func scheduleDirectProbe(runID: UUID, delay: TimeInterval) {
        acquireState()
        probeTask?.cancel()
        releaseState()

        let task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await self?.probeSubnet(runID: runID)
        }

        acquireState()
        probeTask = task
        releaseState()
    }

    private func probeSubnet(runID: UUID) async {
        // Bonjour already answered; do not touch the network again.
        guard !hasAnyDevice(runID: runID) else { return }
        guard let address = LocalNetworkProbe.wifiIPv4Address() else { return }

        acquireState()
        guard activeRunID == runID else {
            releaseState()
            return
        }
        let known = knownEndpoints
        releaseState()

        let gateway = LocalNetworkProbe.gatewayForProbe(
            stateLock.withLock { wifiGateway }, address: address,
            prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
        )
        let neighbours = NetworkRouteTable.neighbourIPv4Addresses()

        let targets = LocalNetworkProbe.probeTargets(
            address: address,
            gateway: gateway,
            neighbours: neighbours,
            known: known,
            prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
        )
        guard !targets.isEmpty else { return }

        guard let found = await firstReachable(targets), !Task.isCancelled else { return }
        // The gateway probe has its own head start, but a slow gateway can lose
        // the race to its own neighbourhood. Report the channel that actually
        // produced the hit, not the one that was scheduled first.
        adopt(
            endpoint: found,
            runID: runID,
            source: found.host == gateway ? .gateway : .probe
        )
    }

    /// Sweeps the subnet, but only after the cheap channels have all had
    /// their turn.
    ///
    /// A head unit is not obliged to take the first address its own DHCP server
    /// hands out — one was observed on `.155` — so the gateway neighbourhood
    /// alone misses real devices. This runs late and only when nothing was
    /// found, because hundreds of TCP connects are not something to do on every launch.
    private func sweepSubnet(runID: UUID) async {
        guard !Task.isCancelled, !hasAnyDevice(runID: runID) else { return }
        guard let address = LocalNetworkProbe.wifiIPv4Address() else { return }

        // DHCP, local network authorization or adbd can finish after the first
        // attempt. Retry the gateway even when it lies outside the bounded /24.
        let prefix = LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24
        let gateway = LocalNetworkProbe.gatewayForProbe(
            stateLock.withLock { wifiGateway }, address: address, prefixLength: prefix
        )
        let targets = LocalNetworkProbe.probeSweep(address: address, prefixLength: prefix, gateway: gateway)
        guard let found = await firstReachable(targets), !Task.isCancelled else { return }
        adopt(endpoint: found, runID: runID, source: found.host == gateway ? .gateway : .probe)
    }

    /// Returns the first target that accepts a TCP connection, or `nil`.
    ///
    /// Bounded concurrency keeps a subnet sweep from opening hundreds of
    /// sockets at once, which iOS throttles hard enough to produce false
    /// negatives.
    private func firstReachable(
        _ targets: [DiscoveryEndpoint],
        batchSize: Int = 64,
        timeout: TimeInterval = 1
    ) async -> DiscoveryEndpoint? {
        var index = 0
        while index < targets.count {
            guard !Task.isCancelled else { return nil }
            let slice = Array(targets[index..<min(index + batchSize, targets.count)])
            let found = await withTaskGroup(of: DiscoveryEndpoint?.self) { group -> DiscoveryEndpoint? in
                for target in slice {
                    group.addTask {
                        await LocalNetworkProbe.isReachable(
                            host: target.host,
                            port: target.port,
                            timeout: timeout
                        ) ? target : nil
                    }
                }
                for await result in group {
                    if let result {
                        group.cancelAll()
                        return result
                    }
                }
                return nil
            }
            if let found { return found }
            index += batchSize
        }
        return nil
    }

    private func hasAnyDevice(runID: UUID) -> Bool {
        acquireState()
        defer { releaseState() }
        guard activeRunID == runID else { return true }
        return !(bonjour.connect.isEmpty && unicast.connect.isEmpty && directEndpoints.isEmpty)
    }

    private func adopt(
        endpoint: DiscoveryEndpoint,
        runID: UUID,
        source: DiscoverySource = .probe
    ) {
        acquireState()
        guard activeRunID == runID, !Task.isCancelled, lastPathSignature != .offline,
              bonjour.connect[endpoint.host] == nil, unicast.connect[endpoint.host] == nil,
              // SSDP and the sweep both run at launch. Whoever lands first owns
              // the port: an SSDP hit may already carry the remembered
              // wireless-debugging port, which a plain 5555 probe would undo.
              directEndpoints[endpoint.host] == nil else {
            releaseState()
            return
        }
        // A probe can outlive the network it started on. Hosts outside the
        // current subnet are only trusted when the app remembers them.
        if !knownEndpoints.contains(endpoint),
           let address = LocalNetworkProbe.wifiIPv4Address(),
           !LocalNetworkProbe.isSameSubnet(address, endpoint.host, prefixLength: LocalNetworkProbe.wifiIPv4PrefixLength() ?? 24) {
            releaseState()
            return
        }
        directEndpoints[endpoint.host] = ProbeRecord(port: endpoint.port, source: source)
        releaseState()
        publishLatest(runID: runID)
    }

    /// A worker can finish while Wi-Fi changes. Read the latest snapshot on
    /// the browser queue instead of enqueueing a list from the old network.
    private func publishLatest(runID: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            self.acquireState()
            guard self.activeRunID == runID, self.lastPathSignature != .offline else {
                self.releaseState()
                return
            }
            let devices = self.mergedDevicesLocked()
            let continuation = self.activeContinuation
            self.releaseState()
            continuation?.yield(.devices(devices))
        }
    }

    // MARK: - Resolution

    private func resolveServices(results: Set<NWBrowser.Result>, kind: BrowserKind, runID: UUID) {
        var fresh: [String: BonjourResolver] = [:]
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            fresh[name] = BonjourResolver(name: name, type: type, domain: domain) { [weak self] resolver, service in
                self?.queue.async { [weak self] in
                    self?.resolved(service, by: resolver, kind: kind, runID: runID)
                }
            }
        }
        acquireState()
        guard activeRunID == runID else {
            releaseState()
            return
        }
        let previous = resolvers.updateValue(fresh, forKey: kind)
        if kind == .connect {
            bonjour.connect = bonjour.connect.filter { fresh[$0.value.id] != nil }
        } else {
            bonjour.pairing = bonjour.pairing.filter { fresh[$0.value.name] != nil }
        }
        let devices = mergedDevicesLocked()
        let continuation = activeContinuation
        releaseState()
        previous?.values.forEach { $0.cancel() }
        continuation?.yield(.devices(devices))
        fresh.values.forEach { $0.start() }
    }

    private func resolved(_ service: WirelessService, by resolver: BonjourResolver, kind: BrowserKind, runID: UUID) {
        acquireState()
        guard activeRunID == runID, resolvers[kind]?[service.name] === resolver else {
            releaseState()
            return
        }
        // Publish immediately. One unresponsive advertisement should not hold
        // up all the other devices in the snapshot.
        bonjour.insert(service, kind: kind)

        let devices = mergedDevicesLocked()
        let continuation = activeContinuation
        releaseState()

        continuation?.yield(.devices(devices))
    }

    /// Bonjour results plus the endpoints found by SSDP and the direct probe.
    ///
    /// A Bonjour record wins on identity because it carries the real ADB
    /// service name, but the SSDP friendly name wins on presentation: "KD-55X85J"
    /// beats "adb-3A4F1B2C-9xQz0w" on a card.
    private func mergedDevicesLocked() -> [DiscoveredDevice] {
        let services = bonjour.includingFallback(unicast)
        var devices = Array(services.connect.values)
        for index in devices.indices {
            let host = devices[index].host
            if let ssdp = ssdpServices[host], let name = ssdp.displayName {
                devices[index].name = name
                devices[index].modelName = ssdp.modelName
            }
            devices[index].source = .bonjour
        }
        for (host, record) in directEndpoints where services.connect[host] == nil {
            let ssdp = ssdpServices[host]
            devices.append(
                DiscoveredDevice(
                    id: "direct:\(host)",
                    // SSDP's friendly name beats a cached `ro.product.model`,
                    // which in turn beats the bare address.
                    name: ssdp?.displayName ?? knownNames[host] ?? "ADB \(host)",
                    host: host,
                    port: record.port,
                    isPaired: false,
                    source: ssdp == nil ? record.source : .ssdp,
                    modelName: ssdp?.modelName
                )
            )
        }
        return WirelessDiscovery.rows(connect: devices, pairing: services.pairing)
    }
}

/// Where a directly probed host came from.
///
/// Kept apart from `DiscoverySource` because a host can be found by SSDP and
/// still end up here carrying the port that SSDP supplied; the record has to
/// remember which channel produced the address, not which one named it.
private struct ProbeRecord {
    var port: UInt16
    var source: DiscoverySource
}
