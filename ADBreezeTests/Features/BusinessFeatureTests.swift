import ComposableArchitecture
import Foundation
import XCTest
@testable import ADBreeze

@MainActor
final class BusinessFeatureTests: XCTestCase {
    func testAppsLoadNormalizesPackageList() async {
        var state = AppsFeature.State()
        state.isLoading = true
        let store = TestStore(initialState: state) { AppsFeature() }

        await store.send(.loaded(.success([
            AppInfo(packageName: "z.package", displayName: "Zulu"),
            AppInfo(packageName: "a.package", displayName: "Alpha"),
            AppInfo(packageName: "z.package", displayName: "Duplicate")
        ]))) {
            $0.isLoading = false
            $0.apps = [
                AppInfo(packageName: "a.package", displayName: "Alpha"),
                AppInfo(packageName: "z.package", displayName: "Duplicate")
            ]
        }
    }

    func testFileLoadSortsDirectoriesBeforeFiles() async {
        var state = FileManagerFeature.State()
        state.isLoading = true
        let directory = file("folder", isDirectory: true)
        let file = file("alpha.txt")
        let store = TestStore(initialState: state) { FileManagerFeature() }

        await store.send(.loaded(path: "/sdcard", .success([file, directory]))) {
            $0.isLoading = false
            $0.entries = [directory, file]
        }
    }

    func testLogcatKeepsBoundedRecentEntries() async {
        let old = log("old")
        var state = LogcatFeature.State()
        state.buffer.append(Array(repeating: old, count: 5_000))
        let recent = log("recent")
        let store = TestStore(initialState: state) { LogcatFeature() }

        await store.send(.received([recent])) {
            $0.buffer.append([recent])
        }
        XCTAssertEqual(store.state.buffer.entries.count, 5_000)
        XCTAssertEqual(store.state.buffer.entries.last, recent)
    }

    func testReconnectStartsWithAnEmptyLogAndNoProcessFilter() async {
        var state = LogcatFeature.State()
        state.isConnected = true
        state.buffer.append([log("offline capture")])
        state.buffer.setFilter(LogcatFilter(exactTag: "test"))
        let store = TestStore(initialState: state) { LogcatFeature() }
        await store.send(.setConnected(false)) { $0.isConnected = false }
        await store.receive(\.stop)
        XCTAssertEqual(store.state.buffer.visible.count, 1)
        await store.send(.setConnected(true)) {
            $0.isConnected = true
            $0.buffer = LogcatBuffer()
        }
    }

    func testPairingRejectsIncompleteInputWithoutStartingNetworkWork() async {
        let store = TestStore(initialState: PairingFeature.State()) { PairingFeature() }

        await store.send(.pair) {
            $0.errorMessage = "Invalid pairing address or code"
        }
    }

    func testRefreshDoesNotCancelInstallOrPackageMutation() async {
        var state = AppsFeature.State()
        state.isConnected = true
        state.isInstalling = true
        let installing = TestStore(initialState: state) { AppsFeature() }
        await installing.send(.load)
        await installing.send(.launch("example"))
        state.isInstalling = false
        state.isMutating = true
        let mutating = TestStore(initialState: state) { AppsFeature() }
        await mutating.send(.load)
        await mutating.send(.installRemote("/example.apk"))
    }

    func testDisconnectRetiresDeviceListsButKeepsPreferences() async {
        var apps = AppsFeature.State()
        apps.isConnected = true
        apps.grantsPermissions = false
        apps.apps = [AppInfo(packageName: "example", displayName: "Example")]
        let appStore = TestStore(initialState: apps) { AppsFeature() }
        await appStore.send(.setConnected(false)) {
            $0.isConnected = false
            $0.apps = []
        }
        await appStore.receive(\.cancel)
        XCTAssertFalse(appStore.state.grantsPermissions)

        var files = FileManagerFeature.State()
        files.isConnected = true
        files.currentPath = "/sdcard/DCIM"
        files.entries = [file("old.txt")]
        files.isWorking = true
        let fileStore = TestStore(initialState: files) { FileManagerFeature() }
        await fileStore.send(.setConnected(false)) {
            $0.isConnected = false
            $0.currentPath = "/sdcard"
            $0.entries = []
        }
        await fileStore.receive(\.cancel) { $0.isWorking = false }
    }

    func testActiveFileOperationBlocksNavigationAndCancelDoesNotPublishDownload() async {
        var state = FileManagerFeature.State()
        state.isConnected = true
        state.isWorking = true
        let store = TestStore(initialState: state) { FileManagerFeature() }
        await store.send(.load("/other"))
        await store.send(.load())
        await store.send(.cancel) { $0.isWorking = false }
        XCTAssertNil(store.state.completedDownload)
    }

    func testDownloadPublishesDestinationOnlyAfterSuccess() async {
        var state = FileManagerFeature.State()
        state.isConnected = true
        let url = URL(fileURLWithPath: "/test.txt")
        let store = TestStore(initialState: state) { FileManagerFeature() } withDependencies: {
            $0.adbClient.pullFileTo = { _, destination in XCTAssertEqual(destination, url) }
        }
        await store.send(.download(file("test.txt"), url)) { $0.isWorking = true }
        await store.receive(\.downloadFinished) {
            $0.isWorking = false
            $0.completedDownload = url
        }
    }

    func testGalleryPreventsOverlappingWritesAndKeepsEntriesOnFailure() async {
        var state = ScreenshotFeature.State()
        state.isConnected = true
        state.hasLoaded = true
        state.isSaving = true
        let metadata = PersistedScreenshotEntry(id: UUID(), timestamp: .distantPast, fileName: "one.png",
            originDeviceID: "test", pixelWidth: 1, pixelHeight: 1, byteCount: 3)
        state.entries = [ScreenshotEntry(metadata: metadata, url: URL(fileURLWithPath: "/one.png"))]
        let store = TestStore(initialState: state) { ScreenshotFeature() }
        await store.send(.capture)
        await store.send(.load)
        await store.send(.clear)
        await store.send(.delete(metadata.id))
        let failure = CocoaError(.fileWriteOutOfSpace)
        await store.send(.galleryUpdated(.failure(failure))) {
            $0.isSaving = false
            $0.errorMessage = failure.localizedDescription
        }
        XCTAssertEqual(store.state.entries, state.entries)
    }

    private func file(_ name: String, isDirectory: Bool = false) -> FileEntry {
        FileEntry(
            name: name,
            permissions: isDirectory ? "drwxr-xr-x" : "-rw-r--r--",
            owner: "root",
            group: "root",
            size: "0",
            date: "2026-08-16",
            time: "12:00",
            isDirectory: isDirectory,
            isSymlink: false,
            symlinkTarget: nil,
            fullPath: "/sdcard/\(name)"
        )
    }

    private func log(_ message: String) -> LogEntry {
        LogEntry(timestamp: "", pid: "", tid: "", level: .info, tag: "test", message: message)
    }
}
