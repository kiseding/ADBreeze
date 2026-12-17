import Foundation
import XCTest
@testable import ADBreeze

final class PersistenceTests: XCTestCase {
    func testImportCleanupOnlyRemovesTheOwnedCopy() throws {
        let original = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).apk")
        defer { try? FileManager.default.removeItem(at: original) }
        let data = Data([1, 2, 3])
        try data.write(to: original)
        let copy = try ImportStaging.copySecurityScopedFile(original)
        XCTAssertEqual(try Data(contentsOf: copy), data)
        XCTAssertEqual(copy.lastPathComponent, original.lastPathComponent)
        ImportStaging.removeCopy(copy)
        ImportStaging.removeCopy(original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: original), data)
    }

    func testShellStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ShellFileStore(directoryURL: directory)
        let expected = ShellPersistenceState(history: [
            ShellHistoryEntry(command: "id", output: "uid=2000", timestamp: .distantPast, isError: false)
        ])

        try store.save(expected)

        XCTAssertEqual(store.load(), expected)
    }

    func testScreenshotStoreRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScreenshotFileStore(directoryURL: directory)
        let id = UUID()
        let data = Data([1, 2, 3])
        let metadata = [PersistedScreenshotEntry(
            id: id,
            timestamp: .distantPast,
            fileName: "\(id).png",
            originDeviceID: "device",
            originDeviceName: nil,
            pixelWidth: 1,
            pixelHeight: 1,
            byteCount: data.count
        )]

        try store.save(metadata, [id: data])
        let loaded = try store.load()

        XCTAssertEqual(loaded.map(\.metadata), metadata)
        let original = try XCTUnwrap(loaded.first)
        XCTAssertEqual(try Data(contentsOf: original.url), data)

        var added = original.metadata
        added.id = UUID()
        added.fileName = "\(added.id).png"
        added.timestamp = .distantFuture
        try store.save([added, original.metadata], [added.id: Data([4, 5, 6])])
        XCTAssertEqual(try store.load().map(\.id), [added.id, id])
        XCTAssertEqual(try Data(contentsOf: original.url), data)

        try store.save(metadata, [:])
        XCTAssertEqual(try store.load(), loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(added.fileName).path))
    }

    func testFailedIncrementalSavePreservesPreviousGallery() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScreenshotFileStore(directoryURL: directory)
        let id = UUID()
        let entry = PersistedScreenshotEntry(id: id, timestamp: .distantPast, fileName: "\(id).png",
            originDeviceID: "device", pixelWidth: 1, pixelHeight: 1, byteCount: 3)
        let saved = try store.save([entry], [id: Data([1, 2, 3])])
        var invalid = entry
        invalid.id = UUID()
        invalid.fileName = "missing.png"
        XCTAssertThrowsError(try store.save([entry, invalid], [:]))
        var candidate = entry
        candidate.id = UUID()
        candidate.fileName = "\(candidate.id).png"
        XCTAssertThrowsError(try store.save([candidate, entry, invalid], [candidate.id: Data([4, 5, 6])]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate.fileName).path))
        XCTAssertThrowsError(try store.save([entry], [id: Data([4, 5, 6])]))
        invalid.byteCount = Int.max
        XCTAssertThrowsError(try store.save([entry, invalid], [:]))
        invalid.fileName = "../bad.png"
        invalid.byteCount = 3
        XCTAssertThrowsError(try store.save([invalid], [invalid.id: Data([1, 2, 3])]))
        XCTAssertEqual(try store.load(), saved)
        XCTAssertEqual(try Data(contentsOf: saved[0].url), Data([1, 2, 3]))
    }

    func testScreenshotBudgetKeepsNewestAndSkipsOversizedEntries() {
        let entries = [screenshotStorageByteLimit - 1, 3, 1, Int.max].map { size in
            PersistedScreenshotEntry(id: UUID(), timestamp: .distantPast, fileName: "test.png",
                originDeviceID: "device", pixelWidth: 1, pixelHeight: 1, byteCount: size)
        }
        XCTAssertEqual(ScreenshotFeature.retained(entries), [entries[0], entries[2]])
    }
}
