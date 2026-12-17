import XCTest
@testable import ADBreeze

final class AppInfoTests: XCTestCase {
    func testAppVersionMatchesReleaseTag() {
        XCTAssertEqual(AppVersion.display("0.1.0"), "v0.1")
        XCTAssertEqual(AppVersion.display("0.1"), "v0.1")
        XCTAssertEqual(AppVersion.display("0.1.2"), "v0.1.2")
        XCTAssertEqual(AppVersion.display("1.0.0"), "v1.0")
    }

    func testLogcatThreadtimeParser() throws {
        let entry = try XCTUnwrap(LogEntry.parse("08-16 12:30:15.123  123  456 E Network: failed"))
        XCTAssertEqual(entry.timestamp, "08-16 12:30:15.123")
        XCTAssertEqual(entry.pid, "123")
        XCTAssertEqual(entry.tid, "456")
        XCTAssertEqual(entry.level, .error)
        XCTAssertEqual(entry.tag, "Network")
        XCTAssertEqual(entry.message, "failed")
    }
}
