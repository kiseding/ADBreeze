import ComposableArchitecture
import Foundation

@Reducer
struct ConnectionFeature {
    @ObservableState
    struct State: Equatable {
        var discoveredDevices: [DiscoveredDevice] = []
        var pairedDevices: [PairedDevice] = []
        var isScanning = false
        var connectionState: ConnectionState = .disconnected
        var connectedDevice: DiscoveredDevice?
        var errorMessage: String?
        /// User explicitly stopped Bonjour. Automatic refreshes must not resume it.
        var discoveryPaused = false
        /// Recoverable network state, shown as a quiet note instead of an error.
        var discoveryHint: String?
        var wifiAddress: String?
        var localAccessDenied = false
        var discoveryFailure: String?
        var discoverySuspended = false
        var waitingForWifi = false
        var connectingTo: DiscoveredDevice?
        /// SHA-256 of the stored ADB public key, or `nil` before one exists.
        var identityFingerprint: String?
        /// One-line feedback for the key import and export actions.
        var identityNote: IdentityNote?
        /// Text the view should place on the pasteboard, then clear.
        var identityClipboard: String?
    }

    enum Action {
        case loadSavedDevices
        case savedDevicesLoaded(Result<[PairedDevice], Error>)
        case startDiscovery
        case refreshDiscovery
        case setBackground(Bool)
        case discoveryEvent(DeviceDiscoveryEvent)
        case stopDiscovery
        case connect(DiscoveredDevice)
        case connectionFinished(DiscoveredDevice, Result<String, Error>)
        case connectionLost(String)
        case disconnect
        case savePairedDevice(PairedDevice)
        case pairedDeviceSaved(Result<[PairedDevice], Error>)
        case forgetDevice(UUID)
        case deviceForgotten(Result<[PairedDevice], Error>)
        case resetIdentity
        case identityReset(Result<Void, Error>)
        /// Re-reads the stored key fingerprint for the identity card.
        case refreshIdentity
        case copyPublicKey
        case exportIdentityKey
        case importIdentityKey(String)
        case identityTextReady(String)
        case identityClipboardCopied
        case identityNote(IdentityNote?)
        /// The connected device reported its model, so discovery can label the
        /// address next time even when it never answers SSDP.
        case deviceNameRemembered(host: String, name: String)
    }

    /// Outcome of a key action, kept free of localized text so the reducer stays
    /// testable and the view owns the wording.
    enum IdentityNote: Equatable {
        case privateKeyCopied
        case keyImported
        case failed(ADBError)
    }

    private enum CancelID { case discovery, connection, model, sessionHealth }

    @Dependency(\.adbClient) var adbClient
    @Dependency(\.deviceDiscoveryClient) var discoveryClient
    @Dependency(\.pairedDevicesClient) var pairedDevicesClient

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            // Key work only throws ADBError; the fallback keeps a stray system
            // error visible instead of swallowing it.
            func identityNote(for error: Error) -> IdentityNote {
                .failed(error as? ADBError ?? .cryptoError(error.localizedDescription))
            }

            switch action {
            case .loadSavedDevices:
                return .run { send in
                    await send(.savedDevicesLoaded(Result { try pairedDevicesClient.load() }))
                }

            case .savedDevicesLoaded(.success(let devices)):
                state.pairedDevices = devices
                state.errorMessage = nil
                return .none

            case .savedDevicesLoaded(.failure(let error)):
                state.errorMessage = error.localizedDescription
                return .none

            case .startDiscovery:
                guard !state.discoverySuspended else { return .none }
                state.discoveryPaused = false
                state.wifiAddress = nil
                state.isScanning = true
                state.localAccessDenied = false
                state.discoveryFailure = nil
                state.waitingForWifi = false
                state.discoveryHint = nil
                state.discoveredDevices = []
                let context = DiscoveryContext(
                    knownEndpoints: state.pairedDevices.compactMap { device -> DiscoveryEndpoint? in
                        guard let port = device.confirmedPort, !device.lastHost.isEmpty else { return nil }
                        return DiscoveryEndpoint(host: device.lastHost, port: port)
                    }
                )
                return .run { send in
                    try Task.checkCancellation()
                    for await event in discoveryClient.start(context) {
                        guard !Task.isCancelled else { return }
                        await send(.discoveryEvent(event))
                    }
                }
                .cancellable(id: CancelID.discovery, cancelInFlight: true)

            case .setBackground(let background):
                guard state.discoverySuspended != background else { return .none }
                state.discoverySuspended = background
                if !background { return .send(.refreshDiscovery) }
                state.isScanning = false
                state.wifiAddress = nil
                state.discoveredDevices = []
                discoveryClient.stop()
                return .cancel(id: CancelID.discovery)

            case .discoveryEvent where state.discoverySuspended || state.discoveryPaused:
                return .none

            case .discoveryEvent(.wifi(let address)):
                state.wifiAddress = address
                return .none

            case .discoveryEvent(.permissionDenied):
                state.localAccessDenied = true
                state.waitingForWifi = false
                state.isScanning = false
                state.discoveredDevices = []
                state.discoveryHint = nil
                state.discoveryFailure = nil
                discoveryClient.stop()
                return .cancel(id: CancelID.discovery)

            case .discoveryEvent where state.localAccessDenied:
                return .none

            case .discoveryEvent(.networkChanged):
                state.discoveryFailure = nil
                state.discoveredDevices = []
                state.isScanning = true
                state.waitingForWifi = false
                state.discoveryHint = String(localized: "Network changed. Scanning again.")
                return .none

            case .discoveryEvent(.ready):
                state.isScanning = false
                state.waitingForWifi = false
                state.discoveryFailure = nil
                state.discoveryHint = nil
                return .none

            case .discoveryEvent(.waiting(let message)):
                state.discoveryFailure = nil
                // The network is between states — a hotspot hand-off looks
                // exactly like this. Keep the spinner alive and say what is
                // happening instead of flashing a failure banner.
                state.isScanning = true
                state.waitingForWifi = true
                state.discoveryHint = message
                return .none

            case .discoveryEvent(.devices(let devices)):
                state.discoveredDevices = WirelessDiscovery.labeled(devices, saved: state.pairedDevices)
                if !devices.isEmpty {
                    state.discoveryHint = nil
                    state.waitingForWifi = false
                }
                return .none

            case .discoveryEvent(.failure(let message)):
                state.waitingForWifi = false
                state.isScanning = false
                state.discoveryHint = nil
                state.discoveryFailure = message
                return .none

            case .refreshDiscovery:
                guard !state.discoveryPaused, !state.discoverySuspended else { return .none }
                return .send(.startDiscovery)

            case .stopDiscovery:
                state.discoveryPaused = true
                state.isScanning = false
                state.discoveryHint = nil
                state.discoveredDevices = []
                state.wifiAddress = nil
                state.discoveryFailure = nil
                state.waitingForWifi = false
                discoveryClient.stop()
                return .cancel(id: CancelID.discovery)

            case .connect(let device):
                guard let endpoint = WirelessDiscovery.endpoint(for: device) else { return .none }
                state.connectionState = .connecting
                state.connectingTo = device
                state.errorMessage = nil
                return .merge(.cancel(id: CancelID.model), .run { send in
                    do {
                        let banner = try await adbClient.connect(endpoint.host, endpoint.port)
                        await send(.connectionFinished(device, .success(banner)))
                    } catch {
                        await send(.connectionFinished(device, .failure(error)))
                    }
                }
                .cancellable(id: CancelID.connection, cancelInFlight: true))

            case .connectionFinished(let device, .success):
                guard let endpoint = WirelessDiscovery.endpoint(for: device) else { return .none }
                state.connectedDevice = device
                state.connectingTo = nil
                state.connectionState = .connected
                // Remember the exact endpoint. A wireless-debugging port is
                // random per boot, so the address that just worked is the only
                // reliable way to find the device next time.
                discoveryClient.rememberEndpoint(endpoint)
                if let index = state.pairedDevices.firstIndex(where: { $0.matches(device.id) }) {
                    state.pairedDevices[index].lastHost = endpoint.host
                    state.pairedDevices[index].lastPort = endpoint.port
                    state.pairedDevices[index].hasConnected = true
                    state.pairedDevices[index].requiresPairing = false
                    do { try pairedDevicesClient.save(state.pairedDevices) }
                    catch { state.errorMessage = error.localizedDescription }
                }
                // Ask the device what it is. This is the only name a head unit
                // that skips SSDP and hides from mDNS will ever get.
                let host = device.host
                return .merge(
                    .run { send in
                        for await message in adbClient.connectionLossEvents() {
                            guard !Task.isCancelled else { return }
                            await send(.connectionLost(message))
                        }
                    }
                    .cancellable(id: CancelID.sessionHealth, cancelInFlight: true),
                    .run { send in
                        guard let model = try? await adbClient.getDeviceProperty("ro.product.model"),
                              !model.isEmpty, !Task.isCancelled else { return }
                        discoveryClient.rememberName(host, model)
                        await send(.deviceNameRemembered(host: host, name: model))
                    }
                    .cancellable(id: CancelID.model, cancelInFlight: true)
                )

            case .deviceNameRemembered(let host, let name):
                for index in state.discoveredDevices.indices {
                    // A real model beats "ADB 192.168.43.155", but an SSDP
                    // friendly name is what the vendor chose to show, so it
                    // stays.
                    guard state.discoveredDevices[index].host == host,
                          state.discoveredDevices[index].source == .probe else { continue }
                    state.discoveredDevices[index].name = name
                }
                return .none

            case .connectionFinished(_, .failure(let error)):
                state.connectedDevice = nil
                state.connectingTo = nil
                state.connectionState = .error(error.localizedDescription)
                state.errorMessage = error.localizedDescription
                return .none

            case .connectionLost(let message):
                guard state.connectionState == .connected else { return .none }
                adbClient.disconnect()
                state.connectedDevice = nil
                state.connectingTo = nil
                state.connectionState = .error(message)
                state.errorMessage = message
                return .merge(
                    .cancel(id: CancelID.connection),
                    .cancel(id: CancelID.model),
                    .cancel(id: CancelID.sessionHealth)
                )

            case .disconnect:
                adbClient.disconnect()
                state.connectedDevice = nil
                state.connectingTo = nil
                state.connectionState = .disconnected
                return .merge(
                    .cancel(id: CancelID.connection),
                    .cancel(id: CancelID.model),
                    .cancel(id: CancelID.sessionHealth)
                )

            case .savePairedDevice(let device):
                var devices = state.pairedDevices.filter { existing in
                    if existing.id == device.id { return false }
                    if !device.guid.isEmpty, existing.guid == device.guid { return false }
                    return true
                }
                devices.append(device)
                let savedDevices = devices
                return .run { send in
                    await send(.pairedDeviceSaved(Result {
                        try pairedDevicesClient.save(savedDevices)
                        return savedDevices
                    }))
                }

            case .pairedDeviceSaved(.success(let devices)),
                 .deviceForgotten(.success(let devices)):
                state.pairedDevices = devices
                state.errorMessage = nil
                return .none

            case .pairedDeviceSaved(.failure(let error)),
                 .deviceForgotten(.failure(let error)):
                state.errorMessage = error.localizedDescription
                return .none

            case .forgetDevice(let id):
                let devices = state.pairedDevices.filter { $0.id != id }
                return .run { send in
                    await send(.deviceForgotten(Result {
                        try pairedDevicesClient.save(devices)
                        return devices
                    }))
                }

            case .resetIdentity:
                return .run { send in
                    do {
                        try await adbClient.resetIdentity()
                        try pairedDevicesClient.reset()
                        try adbClient.completeIdentityReset()
                        await send(.identityReset(.success(())))
                    } catch {
                        await send(.identityReset(.failure(error)))
                    }
                }

            case .identityReset(.success):
                let paused = state.discoveryPaused
                let suspended = state.discoverySuspended
                state = State()
                state.discoveryPaused = paused
                state.discoverySuspended = suspended
                return .send(.refreshIdentity)

            case .identityReset(.failure(let error)):
                state.errorMessage = error.localizedDescription
                return .none

            case .refreshIdentity:
                state.identityFingerprint = adbClient.identityFingerprint()
                return .none

            case .copyPublicKey:
                return .run { send in
                    do {
                        await send(.identityTextReady(try adbClient.publicKeyText()))
                    } catch {
                        await send(.identityNote(identityNote(for: error)))
                    }
                }

            case .exportIdentityKey:
                return .run { send in
                    do {
                        await send(.identityTextReady(try adbClient.exportPrivateKeyPEM()))
                        await send(.identityNote(.privateKeyCopied))
                    } catch {
                        await send(.identityNote(identityNote(for: error)))
                    }
                }

            case .importIdentityKey(let pem):
                return .run { send in
                    do {
                        try adbClient.importPrivateKeyPEM(pem)
                        await send(.refreshIdentity)
                        await send(.identityNote(.keyImported))
                    } catch {
                        await send(.identityNote(identityNote(for: error)))
                    }
                }

            case .identityTextReady(let text):
                state.identityClipboard = text
                return .none

            case .identityClipboardCopied:
                state.identityClipboard = nil
                return .none

            case .identityNote(let note):
                state.identityNote = note
                return .none
            }
        }
    }
}
