import ComposableArchitecture
import Foundation
import ImageIO

@Reducer
struct ScreenshotFeature {
    @ObservableState
    struct State: Equatable {
        var activeDeviceID = DeviceIdentity.unknownID
        var activeDeviceName: String?
        var entries: [ScreenshotEntry] = []
        var isConnected = false
        var hasLoaded = false
        var isLoading = false
        var isCapturing = false
        var isSaving = false
        var errorMessage: String?

        var isBusy: Bool { isLoading || isCapturing || isSaving }
    }

    enum Action {
        case setDevice(id: String, name: String?)
        case setConnected(Bool)
        case load
        case capture
        case captured(Result<Data, Error>)
        case delete(UUID)
        case clear
        case galleryUpdated(Result<[ScreenshotEntry], Error>)
        case cancel
    }

    private enum CancelID { case request }
    @Dependency(\.adbClient) var adbClient
    @Dependency(\.screenshotPersistenceClient) var persistence
    @Dependency(\.date.now) var now
    @Dependency(\.uuid) var uuid

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .setDevice(let id, let name):
                state.activeDeviceID = id
                state.activeDeviceName = name
                return .none

            case .setConnected(let value):
                state.isConnected = value
                return value ? .none : .send(.cancel)

            case .load:
                guard !state.isBusy else { return .none }
                state.isLoading = true
                state.errorMessage = nil
                return .run { send in
                    await send(.galleryUpdated(Result { try persistence.load() }))
                }

            case .capture:
                guard state.isConnected, state.hasLoaded, !state.isBusy else { return .none }
                state.isCapturing = true
                state.errorMessage = nil
                return .run { send in
                    do { await send(.captured(.success(try await adbClient.takeScreenshot()))) }
                    catch { await send(.captured(.failure(error))) }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case .captured(.success(let data)):
                guard state.isCapturing else { return .none }
                state.isCapturing = false
                state.isSaving = true
                let id = uuid()
                let timestamp = now
                let device = state.activeDeviceID
                let name = state.activeDeviceName
                let previous = state.entries.map(\.metadata)
                // Once acquired, a local save must finish even if ADB disconnects.
                return .run { send in
                    let result = Result { () throws -> [ScreenshotEntry] in
                        guard data.count <= screenshotStorageByteLimit else { throw CocoaError(.fileWriteOutOfSpace) }
                        let size = try Self.dimensions(of: data)
                        let entry = PersistedScreenshotEntry(
                            id: id, timestamp: timestamp, fileName: "\(id.uuidString).png",
                            originDeviceID: device, originDeviceName: name,
                            pixelWidth: size.width, pixelHeight: size.height, byteCount: data.count
                        )
                        return try persistence.save(Self.retained([entry] + previous), [id: data])
                    }
                    await send(.galleryUpdated(result))
                }

            case .captured(.failure(let error)):
                state.isCapturing = false
                state.errorMessage = error.localizedDescription
                return .none

            case .delete(let id):
                guard !state.isBusy, state.entries.contains(where: { $0.id == id }) else { return .none }
                state.isSaving = true
                state.errorMessage = nil
                let remaining = state.entries.filter { $0.id != id }.map(\.metadata)
                return .run { send in
                    await send(.galleryUpdated(Result { try persistence.save(remaining, [:]) }))
                }

            case .clear:
                guard !state.isBusy, !state.entries.isEmpty else { return .none }
                state.isSaving = true
                state.errorMessage = nil
                return .run { send in
                    await send(.galleryUpdated(Result {
                        try persistence.clear()
                        return []
                    }))
                }

            case .galleryUpdated(let result):
                state.isLoading = false
                state.isSaving = false
                switch result {
                case .success(let entries):
                    state.hasLoaded = true
                    state.entries = entries
                case .failure(let error):
                    state.errorMessage = error.localizedDescription
                }
                return .none

            case .cancel:
                state.isCapturing = false
                return .cancel(id: CancelID.request)
            }
        }
    }

    static func retained(_ entries: [PersistedScreenshotEntry]) -> [PersistedScreenshotEntry] {
        var remaining = screenshotStorageByteLimit
        return entries.filter { entry in
            guard (0...remaining).contains(entry.byteCount) else { return false }
            remaining -= entry.byteCount
            return true
        }
    }

    private static func dimensions(of data: Data) throws -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (width, height)
    }
}
