import ComposableArchitecture
import Foundation

@Reducer
struct LogcatFeature {
    @ObservableState
    struct State: Equatable {
        var buffer = LogcatBuffer()
        var isConnected = false
        var isCapturing = false
        var errorMessage: String?
    }

    enum Action {
        case setConnected(Bool)
        case start
        case received([LogEntry])
        case setFilter(LogcatFilter)
        case finished
        case failed(Error)
        case stop
        case clear
    }

    private enum CancelID { case stream }
    @Dependency(\.adbClient) var adbClient

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .setConnected(let value):
                // Keep the last capture available offline until the next session.
                if value && !state.isConnected {
                    state.buffer = LogcatBuffer()
                    state.errorMessage = nil
                }
                state.isConnected = value
                return value ? .none : .send(.stop)

            case .start:
                guard state.isConnected, !state.isCapturing else { return .none }
                state.isCapturing = true
                state.errorMessage = nil
                return .run { send in
                    let stream = try await adbClient.openLogcatStream()
                    var decoder = LogcatLineDecoder()
                    do {
                        while true {
                            try Task.checkCancellation()
                            let message = try await stream.readMessage()
                            try Task.checkCancellation()
                            switch message.commandType {
                            case .write:
                                try await stream.sendReady()
                                try Task.checkCancellation()
                                let parsed = decoder.consume(message.data)
                                if !parsed.isEmpty { await send(.received(parsed)) }
                            case .close:
                                await stream.acknowledgeRemoteClose()
                                try Task.checkCancellation()
                                if let last = decoder.finish() { await send(.received([last])) }
                                await send(.finished)
                                return
                            default:
                                continue
                            }
                        }
                    } catch is CancellationError {
                        try? await stream.close()
                    } catch {
                        try? await stream.close()
                        if !Task.isCancelled { await send(.failed(error)) }
                    }
                } catch: { error, send in
                    if !Task.isCancelled { await send(.failed(error)) }
                }
                .cancellable(id: CancelID.stream, cancelInFlight: true)

            case .received(let entries):
                state.buffer.append(entries)
                return .none

            case .setFilter(let filter):
                state.buffer.setFilter(filter)
                return .none

            case .finished:
                state.isCapturing = false
                return .none

            case .failed(let error):
                state.isCapturing = false
                state.errorMessage = error.localizedDescription
                return .none

            case .stop:
                state.isCapturing = false
                return .cancel(id: CancelID.stream)

            case .clear:
                state.buffer.clear()
                return .none
            }
        }
    }
}
