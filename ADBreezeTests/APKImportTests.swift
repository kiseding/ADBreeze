import Foundation
import XCTest
@testable import ADBreeze

final class APKImportTests: XCTestCase {
    private func pickerCopy(_ name: String, bytes: [UInt8]) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(name)
        try Data(bytes).write(to: file)
        return file
    }

    func testPickerCopiesWithSameNameStaySeparate() throws {
        let name = "音乐 App (1).APK"
        let first = try pickerCopy(name, bytes: [1, 2])
        let second = try pickerCopy(name, bytes: [3, 4])
        let a = try ImportedAPK(pickerCopy: first)
        let b = try ImportedAPK(pickerCopy: second)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertNotEqual(a.url, b.url)
        XCTAssertEqual(a.url.lastPathComponent, name)
        XCTAssertEqual(try Data(contentsOf: a.url), Data([1, 2]))
        a.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.url.path))
        XCTAssertEqual(try Data(contentsOf: b.url), Data([3, 4]))
    }

    func testRejectsWrongExtensionAndRemovesInboxCopy() throws {
        for name in ["app.apk.zip", "document", "file.xapk", "archive.apks"] {
            let file = try pickerCopy(name, bytes: [1])
            XCTAssertThrowsError(try ImportedAPK(pickerCopy: file)) { error in
                XCTAssertTrue(error is ImportedAPK.ImportError)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }
    }

    func testRejectsDirectoryNamedAPKWithoutDeletingContents() throws {
        let file = try pickerCopy("test.txt", bytes: [1])
        let folder = file.deletingLastPathComponent().appendingPathComponent("folder.apk", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("child.txt")
        try FileManager.default.moveItem(at: file, to: child)
        XCTAssertThrowsError(try ImportedAPK(pickerCopy: folder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: child.path))
    }

    func testAbandonedImportReleasesItsStagedFile() throws {
        let file = try pickerCopy("demo.apk", bytes: [1])
        var package: ImportedAPK? = try ImportedAPK(pickerCopy: file)
        let staged = try XCTUnwrap(package?.url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.path))
        package = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
    }

    func testUnexpectedInPlaceURLKeepsOriginalEvenWhenRejected() throws {
        let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: true)
        for ext in ["apk", "zip"] {
            let original = documents.appendingPathComponent("\(UUID()).\(ext)")
            defer { try? FileManager.default.removeItem(at: original) }
            let bytes = Data([1, 2, 3])
            try bytes.write(to: original)
            if ext == "apk" {
                let package = try ImportedAPK(pickerCopy: original)
                XCTAssertNotEqual(package.url, original)
                package.remove()
            } else {
                XCTAssertThrowsError(try ImportedAPK(pickerCopy: original))
            }
            XCTAssertEqual(try Data(contentsOf: original), bytes)
        }
    }
}
