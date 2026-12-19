import Foundation
import Network

/// All mutable state and callbacks run on the discovery queue. A connected UDP
/// flow restricts responses to the queried peer's port 5353 on Wi-Fi.
final class UnicastServiceBrowser: @unchecked Sendable {
    private let queue: DispatchQueue
    private let hosts: [String]
    private let update: @Sendable (UnicastServiceBrowser, WirelessServices) -> Void
    private var connections: [String: NWConnection] = [:]
    private var caches: [String: ADBServiceCache] = [:]
    private var previous = WirelessServices()
    private var timer: DispatchSourceTimer?
    private let started = ContinuousClock.now
    private var elapsed: TimeInterval {
        let duration = started.duration(to: .now).components
        return Double(duration.seconds) + Double(duration.attoseconds) / 1e18
    }
    private var ticksUntilQuery = 0
    private var round = 0

    init(queue: DispatchQueue, hosts: [String],
         update: @escaping @Sendable (UnicastServiceBrowser, WirelessServices) -> Void) {
        self.queue = queue
        self.hosts = hosts
        self.update = update
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(400), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func cancel() {
        queue.async {
            self.timer?.cancel()
            self.timer = nil
            self.connections.values.forEach { $0.cancel() }
            self.connections.removeAll()
        }
    }

    private func tick() {
        guard timer != nil else { return }
        let now = elapsed
        publish(now: now)
        if ticksUntilQuery > 0 {
            ticksUntilQuery -= 1
            return
        }
        // Short retries during DHCP and local network authorization. Keep
        // refreshing live services before their ten-second legacy TTL expires.
        let delays = [1, 1, 2, 2, 4]
        ticksUntilQuery = (round < delays.count ? delays[round] : 5) - 1
        round = min(round + 1, delays.count)
        for host in hosts {
            if let connection = connections[host] {
                if case .ready = connection.state { send(ADBServiceMessage.query(), on: connection) }
                continue
            }
            let parameters = NWParameters.udp
            parameters.requiredInterfaceType = .wifi
            let connection = NWConnection(host: NWEndpoint.Host(host), port: 5353, using: parameters)
            connections[host] = connection
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard let self, let connection, self.connections[host] === connection else { return }
                switch state {
                case .ready:
                    self.receive(on: connection, host: host)
                    self.send(ADBServiceMessage.query(), on: connection)
                case .failed, .cancelled:
                    self.connections[host] = nil
                    connection.cancel()
                default: break
                }
            }
            connection.start(queue: queue)
        }
    }

    private func send(_ packet: Data, on connection: NWConnection) {
        connection.send(content: packet, completion: .idempotent)
    }

    private func receive(on connection: NWConnection, host: String) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, let connection, self.connections[host] === connection else { return }
            guard error == nil else {
                self.connections[host] = nil
                connection.cancel()
                return
            }
            if let data, let records = ADBServiceMessage.records(in: data), !records.isEmpty {
                let now = self.elapsed
                self.caches[host, default: ADBServiceCache()].apply(records, now: now)
                let missing = self.caches[host]?.missingPorts(now: now) ?? []
                for instance in missing {
                    self.send(ADBServiceMessage.query(for: instance), on: connection)
                }
                self.publish(now: now)
            }
            self.receive(on: connection, host: host)
        }
    }

    private func publish(now: TimeInterval) {
        var snapshot = WirelessServices()
        for host in hosts {
            caches[host]?.expire(now: now)
            for kind in ADBServiceKind.allCases {
                if let service = caches[host]?.service(kind, host: host, now: now) {
                    snapshot.insert(service, kind: kind)
                }
            }
        }
        guard snapshot != previous else { return }
        previous = snapshot
        update(self, snapshot)
    }
}
