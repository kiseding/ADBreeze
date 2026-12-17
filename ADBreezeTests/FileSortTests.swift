import Foundation
import XCTest
@testable import ADBreeze

final class FileSortTests: XCTestCase {
    private func item(_ name: String, size: String = "0", date: String = "2026-10-01",
                      time: String = "08:00:00", folder: Bool = false) -> FileEntry {
        FileEntry(name: name, permissions: "", owner: "", group: "", size: size, date: date, time: time,
                  isDirectory: folder, isSymlink: false, symlinkTarget: nil, fullPath: "/sdcard/\(name)")
    }

    func testSizeSortUsesNumericSizesAndKeepsDirectoriesFirst() {
        let folder = item("z", folder: true)
        let large = item("big", size: "10000000000")
        let small = item("small", size: "99")
        let unknown = item("other", size: "")
        XCTAssertEqual(FileSort.largest.ordered([unknown, small, folder, large]), [folder, large, small, unknown])
    }

    func testNewestUsesBothDateAndTimeAndBreaksTiesByName() {
        let first = item("a", time: "16:00:00")
        let second = item("b", time: "16:00:00")
        let morning = item("c")
        let previous = item("d", date: "2026-09-30", time: "23:59:59")
        XCTAssertEqual(FileSort.newest.ordered([previous, morning, second, first]), [first, second, morning, previous])
    }
}
