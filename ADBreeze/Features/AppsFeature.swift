import ComposableArchitecture
import ConcurrencyExtras
import Foundation

@Reducer
struct AppsFeature {
    @ObservableState
    struct State: Equatable {
        var apps: [AppInfo] = []
        var isConnected = false
        var isLoading = false
        var isMutating = false
        var isInstalling = false
        var canStartRequest: Bool { isConnected && !isLoading && !isMutating && !isInstalling }
        var installProgress: InstallProgress?
        /// `pm install -g`: grant every runtime permission the package declares.
        /// Android Studio does the same, and a manual device install would
        /// otherwise stop at a permission dialog the user cannot reach from here.
        var grantsPermissions = true
        var errorMessage: String?
    }

    enum Action {
        case setConnected(Bool)
        case load
        case loaded(Result<[AppInfo], Error>)
        case uninstall(String)
        case forceStop(String)
        case clearData(String)
        case launch(String)
        case mutationFinished(package: String, removesPackage: Bool, Result<Void, Error>)
        case install(ImportedAPK)
        case installRemote(String)
        case installProgressed(TransferProgress)
        case installUploadFinished
        case installFinished(Result<Void, Error>)
        case setGrantsPermissions(Bool)
        case cancel
    }

    private enum CancelID { case request }
    @Dependency(\.adbClient) var adbClient

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .setConnected(let value):
                state.isConnected = value
                guard !value else { return .none }
                state.apps = []
                state.errorMessage = nil
                return .send(.cancel)

            case .load:
                guard state.canStartRequest else { return .none }
                state.isLoading = true
                state.errorMessage = nil
                return .run { send in
                    do {
                        await send(.loaded(.success(try await adbClient.listApplications(true))))
                    } catch {
                        await send(.loaded(.failure(error)))
                    }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case .loaded(.success(let packages)):
                state.isLoading = false
                var unique: [String: AppInfo] = [:]
                for app in packages { unique[app.packageName] = app }
                state.apps = unique.values.sorted { $0.packageName < $1.packageName }
                clearFinishedInstall(&state)
                return .none

            case .loaded(.failure(let error)):
                state.isLoading = false
                state.errorMessage = error.localizedDescription
                clearFinishedInstall(&state)
                return .none

            case .uninstall(let package):
                return mutate(&state, package: package, removesPackage: true) {
                    _ = try await adbClient.uninstallPackage(package, false)
                }

            case .forceStop(let package):
                return mutate(&state, package: package, removesPackage: false) {
                    try await adbClient.forceStopApp(package)
                }

            case .clearData(let package):
                return mutate(&state, package: package, removesPackage: false) {
                    _ = try await adbClient.clearAppData(package)
                }

            case .launch(let package):
                return mutate(&state, package: package, removesPackage: false) {
                    _ = try await adbClient.shell("monkey -p \(adbShellQuote(package)) 1")
                }

            case .mutationFinished(let package, let removesPackage, .success):
                state.isMutating = false
                if removesPackage {
                    state.apps.removeAll { $0.packageName == package }
                }
                return .none

            case .mutationFinished(_, _, .failure(let error)):
                state.isMutating = false
                state.errorMessage = error.localizedDescription
                return .none

            case .install(let package):
                guard state.canStartRequest else { return .none }
                state.isInstalling = true
                state.errorMessage = nil
                state.installProgress = InstallProgress(
                    fileName: package.url.lastPathComponent,
                    phase: .uploading
                )
                let grantsPermissions = state.grantsPermissions
                return .run { send in
                    defer { package.remove() }
                    guard !Task.isCancelled else { return }
                    let remotePath = "/data/local/tmp/iadb-install-\(UUID().uuidString).apk"
                    let flags = grantsPermissions ? "-r -g" : "-r"
                    // The SYNC service reports every 64 KiB chunk; the throttle
                    // keeps that flood from rebuilding the banner thousands of
                    // times for a large package.
                    let throttle = LockIsolated(InstallProgressThrottle())
                    let reporter = TransferProgressReporter { progress in
                        guard throttle.withValue({ $0.shouldReport(progress) }) else { return }
                        await send(.installProgressed(progress))
                    }
                    let fileSize = (try? package.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    do {
                        try await adbClient.pushFileWithProgress(package.url, remotePath, 0o644, reporter)
                        try Task.checkCancellation()
                        await send(.installUploadFinished)
                        try await Self.installPushedAPK(
                            remotePath: remotePath,
                            fileSize: fileSize,
                            flags: flags,
                            shell: adbClient.shell
                        )
                        _ = try? await adbClient.shell("rm -f \(adbShellQuote(remotePath))")
                        await send(.installFinished(.success(())))
                    } catch {
                        _ = try? await adbClient.shell("rm -f \(adbShellQuote(remotePath))")
                        await send(.installFinished(.failure(error)))
                    }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case .installProgressed(let progress):
                guard var current = state.installProgress else { return .none }
                current.completedUnits = progress.completedUnits
                if let totalUnits = progress.totalUnits {
                    current.totalUnits = totalUnits
                }
                state.installProgress = current
                return .none

            case .installUploadFinished:
                state.installProgress?.phase = .installing
                return .none

            case .setGrantsPermissions(let value):
                state.grantsPermissions = value
                return .none

            case .installRemote(let path):
                guard state.canStartRequest else { return .none }
                guard path.hasPrefix("/") else {
                    state.errorMessage = "Destination must be absolute"
                    return .none
                }
                state.isInstalling = true
                state.errorMessage = nil
                state.installProgress = InstallProgress(
                    fileName: (path as NSString).lastPathComponent,
                    phase: .installing
                )
                let grantsPermissions = state.grantsPermissions
                return .run { send in
                    let flags = grantsPermissions ? "-r -g" : "-r"
                    do {
                        let output = try await adbClient.shell("pm install \(flags) \(adbShellQuote(path))")
                        try Self.validateInstallOutput(output)
                        await send(.installFinished(.success(())))
                    } catch {
                        await send(.installFinished(.failure(error)))
                    }
                }
                .cancellable(id: CancelID.request, cancelInFlight: true)

            case .installFinished(.success):
                state.isInstalling = false
                // Keep the banner on screen with a completed state; the reload
                // that follows clears it once the fresh list is in.
                state.installProgress?.phase = .installed
                return .send(.load)

            case .installFinished(.failure(let error)):
                state.isInstalling = false
                state.installProgress = nil
                state.errorMessage = error.localizedDescription
                return .none

            case .cancel:
                state.isLoading = false
                state.isMutating = false
                state.isInstalling = false
                state.installProgress = nil
                return .cancel(id: CancelID.request)
            }
        }
    }

    /// Drops the success banner once the refreshed list is back, so it does
    /// not linger after it has already told the user what happened.
    private func clearFinishedInstall(_ state: inout State) {
        guard state.installProgress?.phase == .installed else { return }
        state.installProgress = nil
    }

    /// Stream the staged APK into `pm install -S <size>` over shell stdin so
    /// `system_server` does not need direct read access to `/data/local/tmp`
    /// (which fails with exit 255 / "Failed to parse APK file" on Android 8–10
    /// head units when `umask` or SELinux restricts the file). Falls back to
    /// path-based `pm install` only if `-S` itself is unsupported.
    private static func installPushedAPK(
        remotePath: String,
        fileSize: Int,
        flags: String,
        shell: @Sendable (String) async throws -> String
    ) async throws {
        let quotedPath = adbShellQuote(remotePath)
        guard fileSize > 0 else {
            let output = try await shell("chmod 644 \(quotedPath) 2>/dev/null; pm install \(flags) \(quotedPath)")
            try validateInstallOutput(output)
            return
        }
        do {
            let output = try await shell("pm install \(flags) -S \(fileSize) < \(quotedPath)")
            try validateInstallOutput(output)
        } catch {
            if let adbError = error as? ADBError, adbError.isTransportLost {
                throw error
            }
            let message = error.localizedDescription
            if message.contains("INSTALL_FAILED") || message.contains("Failure [") {
                throw error
            }
            let output = try await shell("chmod 644 \(quotedPath) 2>/dev/null; pm install \(flags) \(quotedPath)")
            try validateInstallOutput(output)
        }
    }

    private static func validateInstallOutput(_ output: String) throws {
        if output.contains("Failure [") && !output.contains("Success") {
            throw ADBError.commandFailed(output)
        }
    }

    private func mutate(
        _ state: inout State,
        package: String,
        removesPackage: Bool,
        operation: @escaping @Sendable () async throws -> Void
    ) -> Effect<Action> {
        guard state.canStartRequest else { return .none }
        state.isMutating = true
        state.errorMessage = nil
        return .run { send in
            do {
                try await operation()
                await send(.mutationFinished(package: package, removesPackage: removesPackage, .success(())))
            } catch {
                await send(.mutationFinished(package: package, removesPackage: removesPackage, .failure(error)))
            }
        }
        .cancellable(id: CancelID.request, cancelInFlight: true)
    }
}
