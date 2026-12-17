import Darwin
import Foundation

/// Resolve the advertised SRV record without opening a TCP connection to adbd.
/// NetService, its delegate callbacks, and retries stay on the main run loop.
final class BonjourResolver: NSObject, NetServiceDelegate, @unchecked Sendable {
    private let name: String
    private let type: String
    private let domain: String
    private let completion: @Sendable (BonjourResolver, WirelessService) -> Void
    private var service: NetService?
    private var cancelled = false
    private var attempts = 0

    init(name: String, type: String, domain: String,
         completion: @escaping @Sendable (BonjourResolver, WirelessService) -> Void) {
        self.name = name
        self.type = type.hasSuffix(".") ? type : type + "."
        self.domain = domain.isEmpty ? "local." : domain
        self.completion = completion
    }

    func start() {
        DispatchQueue.main.async { [weak self] in self?.resolve() }
    }

    func cancel() {
        DispatchQueue.main.async {
            self.cancelled = true
            self.stopService()
        }
    }

    private func stopService() {
        service?.delegate = nil
        service?.stop()
        service = nil
    }

    private func resolve() {
        guard !cancelled else { return }
        attempts += 1
        let request = NetService(domain: domain, type: type, name: name)
        service = request
        request.delegate = self
        request.schedule(in: .main, forMode: .common)
        request.resolve(withTimeout: 4)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender === service else { return }
        guard let port = UInt16(exactly: sender.port), port > 0,
              let host = Self.preferredHost(sender.addresses ?? []) else {
            retry()
            return
        }
        stopService()
        completion(self, WirelessService(name: name, host: host, port: port))
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        if sender === service { retry() }
    }

    private func retry() {
        stopService()
        guard attempts < 3 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(attempts)) { [weak self] in self?.resolve() }
    }

    private static func preferredHost(_ addresses: [Data]) -> String? {
        var fallback: String?
        for data in addresses {
            guard data.count >= MemoryLayout<sockaddr>.size, data.count <= MemoryLayout<sockaddr_storage>.size else { continue }
            var storage = sockaddr_storage()
            _ = withUnsafeMutableBytes(of: &storage) { data.copyBytes(to: $0) }
            let family = Int32(storage.ss_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = withUnsafePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo($0, socklen_t(data.count), &host, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST)
                }
            }
            guard status == 0 else { continue }
            let value = String(cString: host)
            if family == AF_INET { return value }
            fallback = fallback ?? value
        }
        return fallback
    }
}
