import ComposableArchitecture
import ConcurrencyExtras
import Foundation
import XCTest
@testable import ADBreeze

@MainActor
final class AppsInstallTests: XCTestCase {
    private func makeStore(
        grants: Bool,
        command: LockIsolated<String?>
    ) -> TestStore<AppsFeature.State, AppsFeature.Action> {
        var state = AppsFeature.State()
        state.isConnected = true
        state.grantsPermissions = grants
        return TestStore(initialState: state) { AppsFeature() } withDependencies: {
            $0.adbClient.shell = { value in
                command.withValue { $0 = value }
                return ""
            }
            $0.adbClient.listApplications = { _ in [] }
        }
    }

    private func driveInstall(
        _ store: TestStore<AppsFeature.State, AppsFeature.Action>,
        path: String,
        fileName: String
    ) async {
        await store.send(.installRemote(path)) {
            $0.isInstalling = true
            $0.installProgress = InstallProgress(fileName: fileName, phase: .installing)
        }
        await store.receive(\.installFinished) {
            $0.isInstalling = false
            $0.installProgress?.phase = .installed
        }
        await store.receive(\.load) {
            $0.isLoading = true
        }
        await store.receive(\.loaded) {
            $0.isLoading = false
            $0.apps = []
            $0.installProgress = nil
        }
    }

    func testInstallGrantsRuntimePermissionsByDefault() async {
        let command = LockIsolated<String?>(nil)
        let store = makeStore(grants: true, command: command)

        await driveInstall(store, path: "/data/local/tmp/demo.apk", fileName: "demo.apk")

        XCTAssertEqual(command.value, "pm install -r -g '/data/local/tmp/demo.apk'")
    }

    func testLocalInstallUploadsThePickerCopyAndCleansUp() async throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("My app \(UUID()).apk")
        defer { try? FileManager.default.removeItem(at: inbox) }
        let data = Data([0x50, 0x4b, 3, 4])
        try data.write(to: inbox)
        let package = try ImportedAPK(pickerCopy: inbox)
        let source = package.url
        let uploaded = LockIsolated<URL?>(nil)
        var state = AppsFeature.State()
        state.isConnected = true
        let store = TestStore(initialState: state) { AppsFeature() } withDependencies: {
            $0.adbClient.pushFileWithProgress = { url, _, _, _ in
                uploaded.withValue { $0 = url }
                XCTAssertEqual(try Data(contentsOf: url), data)
            }
            $0.adbClient.shell = { _ in "Success" }
            $0.adbClient.listApplications = { _ in [] }
        }
        await store.send(.install(package)) {
            $0.isInstalling = true
            $0.installProgress = InstallProgress(fileName: inbox.lastPathComponent, phase: .uploading)
        }
        await store.receive(\.installUploadFinished) { $0.installProgress?.phase = .installing }
        await store.receive(\.installFinished) {
            $0.isInstalling = false
            $0.installProgress?.phase = .installed
        }
        await store.receive(\.load) { $0.isLoading = true }
        await store.receive(\.loaded) {
            $0.isLoading = false
            $0.installProgress = nil
        }
        await store.finish()
        XCTAssertEqual(uploaded.value, source)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testInstallSkipsTheGrantFlagWhenTheToggleIsOff() async {
        let command = LockIsolated<String?>(nil)
        let store = makeStore(grants: false, command: command)

        await driveInstall(store, path: "/data/local/tmp/demo.apk", fileName: "demo.apk")

        XCTAssertEqual(command.value, "pm install -r '/data/local/tmp/demo.apk'")
    }

    func testInstallKeepsAPathWithSpacesInOneArgument() async {
        let command = LockIsolated<String?>(nil)
        let store = makeStore(grants: true, command: command)

        await driveInstall(
            store,
            path: "/data/local/tmp/my app.apk",
            fileName: "my app.apk"
        )

        XCTAssertEqual(command.value, "pm install -r -g '/data/local/tmp/my app.apk'")
    }

    func testLocalInstallStreamsViaStdinAndFallsBackOnlyIfStreamFlagIsUnsupported() async throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent("demo-\(UUID()).apk")
        defer { try? FileManager.default.removeItem(at: inbox) }
        try Data([0x50, 0x4b, 3, 4, 5, 6]).write(to: inbox)
        let package = try ImportedAPK(pickerCopy: inbox)
        let commands = LockIsolated<[String]>([])
        var state = AppsFeature.State()
        state.isConnected = true
        let store = TestStore(initialState: state) { AppsFeature() } withDependencies: {
            $0.adbClient.pushFileWithProgress = { _, _, _, _ in }
            $0.adbClient.shell = { command in
                commands.withValue { $0.append(command) }
                if command.contains(" -S ") {
                    throw ADBError.commandFailed("Exit status 1: Unknown option: -S")
                }
                return "Success"
            }
            $0.adbClient.listApplications = { _ in [] }
        }
        await store.send(.install(package)) {
            $0.isInstalling = true
            $0.installProgress = InstallProgress(fileName: inbox.lastPathComponent, phase: .uploading)
        }
        await store.receive(\.installUploadFinished) { $0.installProgress?.phase = .installing }
        await store.receive(\.installFinished) {
            $0.isInstalling = false
            $0.installProgress?.phase = .installed
        }
        await store.receive(\.load) { $0.isLoading = true }
        await store.receive(\.loaded) {
            $0.isLoading = false
            $0.installProgress = nil
        }
        await store.finish()
        let ran = commands.value
        XCTAssertEqual(ran.count, 3)
        XCTAssertTrue(ran[0].hasPrefix("pm install -r -g -S 6 < '/data/local/tmp/iadb-install-"))
        XCTAssertTrue(ran[1].contains("chmod 644 '/data/local/tmp/iadb-install-"))
        XCTAssertTrue(ran[1].contains("pm install -r -g '/data/local/tmp/iadb-install-"))
        XCTAssertTrue(ran[2].hasPrefix("rm -f '/data/local/tmp/iadb-install-"))
    }

    func testInstallSurfacesZeroExitFailureOutput() async {
        var state = AppsFeature.State()
        state.isConnected = true
        let store = TestStore(initialState: state) { AppsFeature() } withDependencies: {
            $0.adbClient.shell = { _ in "Failure [INSTALL_FAILED_OLDER_SDK]" }
        }
        await store.send(.installRemote("/data/local/tmp/demo.apk")) {
            $0.isInstalling = true
            $0.installProgress = InstallProgress(fileName: "demo.apk", phase: .installing)
        }
        await store.receive(\.installFinished) {
            $0.isInstalling = false
            $0.installProgress = nil
            $0.errorMessage = ADBError.commandFailed("Failure [INSTALL_FAILED_OLDER_SDK]").localizedDescription
        }
    }
}
