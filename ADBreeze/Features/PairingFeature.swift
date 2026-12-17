import ComposableArchitecture
import Foundation

@Reducer
struct PairingFeature {
    @ObservableState
    struct State: Equatable {
        var host = ""
        var port = ""
        var code = ""
        var isPairing = false
        var pairedDeviceName: String?
        var pairedDeviceGUID: String?
        var errorMessage: String?
    }

    enum Action {
        case prepare(host: String, port: UInt16?)
        case setHost(String)
        case setPort(String)
        case setCode(String)
        case pair
        case completed(name: String, guid: String)
        case failed(Error)
        case cancel
    }

    private enum CancelID { case pairing }
    @Dependency(\.adbPairing) var adbPairing

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .prepare(let host, let port):
                state = State()
                state.host = host
                state.port = port.map { String($0) } ?? ""
                return .cancel(id: CancelID.pairing)

            case .setHost(let host):
                if WirelessDiscovery.isBulkEdit(from: state.host, to: host),
                   let endpoint = WirelessDiscovery.manualEndpoint(host: host, port: "") {
                    state.host = endpoint.host
                    state.port = String(endpoint.port)
                } else {
                    state.host = host
                }
                state.errorMessage = nil
                return .none

            case .setPort(let port):
                state.port = port.filter(\.isNumber)
                state.errorMessage = nil
                return .none

            case .setCode(let code):
                state.code = String(code.filter(\.isNumber).prefix(6))
                state.errorMessage = nil
                return .none

            case .pair:
                guard !state.isPairing else { return .none }
                guard let endpoint = WirelessDiscovery.manualEndpoint(host: state.host, port: state.port),
                      let code = try? ADBPairing.normalizedPairingCode(state.code) else {
                    state.errorMessage = "Invalid pairing address or code"
                    return .none
                }
                state.isPairing = true
                state.host = endpoint.host
                state.port = String(endpoint.port)
                state.errorMessage = nil
                return .run { send in
                    do {
                        let peer = try await adbPairing.pair(endpoint.host, endpoint.port, code)
                        try Task.checkCancellation()
                        await send(.completed(name: peer.name, guid: peer.guid))
                    } catch is CancellationError {
                    } catch {
                        await send(.failed(error))
                    }
                }
                .cancellable(id: CancelID.pairing, cancelInFlight: true)

            case .completed(let name, let guid):
                state.isPairing = false
                state.code = ""
                state.pairedDeviceName = name
                state.pairedDeviceGUID = guid
                return .none

            case .failed(let error):
                state.isPairing = false
                state.errorMessage = error.localizedDescription
                return .none

            case .cancel:
                state.isPairing = false
                state.code = ""
                return .cancel(id: CancelID.pairing)
            }
        }
    }
}
