import Foundation
import XCTest
@testable import ADBreeze

final class LogcatBufferTests: XCTestCase {
    func testExportUsesOnlyTheSelectedProcessAndTagAtSnapshotTime() {
        let rows = ["42 10 E Net: 中文", "142 10 E Net: hidden", "42 10 E Network: hidden", "42 10 I Net: hidden"]
            .compactMap { LogEntry.parse("08-16 12:30:15.123 " + $0) }
        var buffer = LogcatBuffer()
        buffer.append(rows)
        buffer.setFilter(LogcatFilter(levels: [.error, .fatal], processID: "42", exactTag: "Net"))
        let snapshot = LogcatSnapshot(rows: buffer.visible)
        buffer.append(rows)
        XCTAssertEqual(buffer.visible.count, 2)
        buffer.clear()
        XCTAssertEqual(String(decoding: snapshot.encoded(), as: UTF8.self), "08-16 12:30:15.123 42 10 E Net: 中文\n")
    }

    func testUnstructuredLogTextIsPreservedInExport() {
        let message = "long unstructured line with many words and spaces"
        XCTAssertEqual(LogEntry.parse(message)?.logLine, message)
    }

    func testTextBudgetEvictsOldMatchesAndResets() {
        var buffer = LogcatBuffer()
        let large = String(repeating: "网", count: 20_000)
        let rows = (0..<160).map { index in
            LogEntry(timestamp: "", pid: "1", tid: "", level: .info, tag: index % 3 == 0 ? "Focus" : "Other", message: large)
        }
        buffer.setFilter(LogcatFilter(exactTag: "Focus"))
        buffer.append(Array(rows.prefix(100)))
        buffer.append(Array(rows.dropFirst(100)))
        XCTAssertTrue(buffer.hasTrimmed)
        XCTAssertTrue(buffer.textBytes <= LogcatBuffer.byteLimit)
        XCTAssertTrue(buffer.textBytes + rows[0].textBytes > LogcatBuffer.byteLimit)
        XCTAssertEqual(buffer.entries, Array(rows.suffix(buffer.entries.count)))
        XCTAssertEqual(buffer.visible, buffer.entries.filter { $0.tag == "Focus" })
        buffer.clear()
        XCTAssertEqual(buffer.textBytes, 0)
        XCTAssertEqual(buffer.hasTrimmed, false)
    }

    func testDecodesUTF8AcrossPacketsAndFlushesOnlyOnce() {
        var decoder = LogcatLineDecoder()
        let first = Data("--- beginning of main\r\n08-16 12:30:15.123  123  456 E Net: 中文".utf8)
        XCTAssertTrue(decoder.consume(first.dropLast()).isEmpty)
        let second = first.suffix(1) + Data("\r\nnext\nlast".utf8)
        XCTAssertEqual(decoder.consume(second).map(\.message), ["中文", "next"])
        XCTAssertEqual(decoder.finish()?.message, "last")
        XCTAssertNil(decoder.finish())
    }

    func testOversizedLineIsDroppedThroughItsDelimiter() {
        var decoder = LogcatLineDecoder()
        XCTAssertTrue(decoder.consume(Data(repeating: 65, count: LogcatLineDecoder.maxLineBytes)).isEmpty)
        XCTAssertTrue(decoder.consume(Data("overflow".utf8)).isEmpty)
        XCTAssertEqual(decoder.consume(Data("suffix\nkept\n".utf8)).map(\.message), ["kept"])
    }

    func testIncrementalFilterTracksEvictionClearAndLargeBatches() {
        var buffer = LogcatBuffer()
        let rows = (0...LogcatBuffer.limit).map { index in
            LogEntry(timestamp: "", pid: "42", tid: "", level: index.isMultiple(of: 2) ? .info : .debug,
                     tag: "Net", message: "row \(index)")
        }
        buffer.append(Array(rows.prefix(3)))
        buffer.setFilter(LogcatFilter(query: "  NET ", levels: [.info]))
        XCTAssertEqual(buffer.visible, [rows[0], rows[2]])
        buffer.append(Array(rows.dropFirst(3)))
        XCTAssertEqual(buffer.visible, rows.dropFirst().filter { $0.level == .info })
        buffer.setFilter(LogcatFilter(query: "42"))
        XCTAssertEqual(buffer.visible, Array(rows.dropFirst()))
        buffer.setFilter(LogcatFilter(query: "row 5000"))
        buffer.clear()
        XCTAssertTrue(buffer.visible.isEmpty)
        buffer.append(rows)
        XCTAssertEqual(buffer.visible, [rows[5000]])
        buffer.setFilter(LogcatFilter())
        XCTAssertEqual(buffer.visible, Array(rows.dropFirst()))
    }

    func testRepeatedBatchesMatchFullSearchAcrossWindowBoundaries() {
        var buffer = LogcatBuffer()
        var reference: [LogEntry] = []
        for batch in 0..<64 {
            let rows = (0..<(137 + batch)).map { index in
                LogEntry(timestamp: "", pid: "7", tid: "", level: index.isMultiple(of: 3) ? .error : .info,
                         tag: "App", message: "batch \(batch) line \(index)")
            }
            if batch == 0 || batch == 38 {
                buffer.setFilter(LogcatFilter(query: batch == 0 ? "line 1" : "line 7", levels: [.error]))
            }
            buffer.append(rows)
            reference = Array((reference + rows).suffix(5_000))
            let needle = batch < 38 ? "line 1" : "line 7"
            XCTAssertEqual(buffer.visible, reference.filter { $0.level == .error && $0.message.contains(needle) })
        }
    }
}
