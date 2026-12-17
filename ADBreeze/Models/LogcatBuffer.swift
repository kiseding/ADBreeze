import Foundation

/// A transport packet may end anywhere, including halfway through a UTF-8 scalar.
struct LogcatLineDecoder {
    static let maxLineBytes = 64 * 1024
    private var partial = Data()
    private var skippingOversizedLine = false

    mutating func consume(_ data: Data) -> [LogEntry] {
        var entries: [LogEntry] = []
        var start = data.startIndex
        while let end = data[start...].firstIndex(of: 0x0A) {
            let segment = data[start..<end]
            if !skippingOversizedLine, segment.count <= Self.maxLineBytes - partial.count {
                if partial.isEmpty {
                    if let entry = LogEntry.parse(String(decoding: segment, as: UTF8.self)) {
                        entries.append(entry)
                    }
                } else {
                    partial.append(segment)
                    if let entry = finish() { entries.append(entry) }
                }
            }
            skippingOversizedLine = false
            partial.removeAll(keepingCapacity: true)
            start = data.index(after: end)
        }
        let tail = data[start...]
        if tail.count > Self.maxLineBytes - partial.count {
            // Discard through the next delimiter so a suffix never becomes a fake line.
            skippingOversizedLine = true
            partial.removeAll()
        } else if !skippingOversizedLine {
            partial.append(tail)
        }
        return entries
    }

    mutating func finish() -> LogEntry? {
        defer {
            partial.removeAll(keepingCapacity: true)
            skippingOversizedLine = false
        }
        guard !partial.isEmpty, !skippingOversizedLine else { return nil }
        return LogEntry.parse(String(decoding: partial, as: UTF8.self))
    }
}

extension LogEntry {
    var logLine: String {
        if timestamp.isEmpty && tag.isEmpty { return message }
        return "\(timestamp) \(pid) \(tid) \(level.rawValue) \(tag): \(message)"
    }

    // Bound text independently of the row count. Includes separators and newline.
    var textBytes: Int {
        timestamp.utf8.count + pid.utf8.count + tid.utf8.count + tag.utf8.count + message.utf8.count + 8
    }
}

struct LogcatSnapshot {
    let rows: [LogEntry]

    func encoded() -> Data {
        var data = Data()
        for row in rows {
            data.append(contentsOf: row.logLine.utf8)
            data.append(0x0A)
        }
        return data
    }
}

struct LogcatFilter: Equatable {
    var query = ""
    var levels = Set(LogEntry.LogLevel.allCases)
    var processID: String?
    var exactTag: String?

    fileprivate var isActive: Bool {
        processID != nil || exactTag != nil || !query.isEmpty || levels.count != LogEntry.LogLevel.allCases.count
    }

    fileprivate func matches(_ entry: LogEntry) -> Bool {
        guard levels.contains(entry.level) else { return false }
        if let processID, processID != entry.pid { return false }
        if let exactTag, exactTag != entry.tag { return false }
        return query.isEmpty || entry.tag.localizedCaseInsensitiveContains(query)
            || entry.message.localizedCaseInsensitiveContains(query) || entry.pid.contains(query)
    }
}

/// Only re-evaluate historical rows when the filter changes. With no filter,
/// the view reads the original array directly and no second array is kept.
struct LogcatBuffer: Equatable {
    static let limit = 5_000
    static let byteLimit = 8 * 1024 * 1024
    private(set) var textBytes = 0
    private(set) var hasTrimmed = false
    private(set) var entries: [LogEntry] = []
    private(set) var filter = LogcatFilter()
    private var matches: [LogEntry] = []

    var visible: [LogEntry] { filter.isActive ? matches : entries }

    mutating func setFilter(_ newFilter: LogcatFilter) {
        var normalized = newFilter
        normalized.query = normalized.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized != filter else { return }
        filter = normalized
        matches = filter.isActive ? entries.filter(filter.matches) : []
    }

    mutating func append(_ batch: [LogEntry]) {
        guard !batch.isEmpty else { return }
        let incoming = batch.suffix(Self.limit)
        entries.append(contentsOf: incoming)
        if filter.isActive { matches.append(contentsOf: incoming.filter(filter.matches)) }
        for row in incoming { textBytes += row.textBytes }
        var expired = 0
        while entries.count - expired > Self.limit || textBytes > Self.byteLimit {
            textBytes -= entries[expired].textBytes
            expired += 1
        }
        if batch.count > incoming.count || expired > 0 { hasTrimmed = true }
        if expired > 0 {
            // The matches are in arrival order. Walk only the evicted prefix.
            var count = 0
            for entry in entries.prefix(expired) where count < matches.count {
                if matches[count].id == entry.id { count += 1 }
            }
            if count > 0 { matches.removeFirst(count) }
            entries.removeFirst(expired)
        }
    }

    mutating func clear() {
        textBytes = 0
        hasTrimmed = false
        entries = []
        matches = []
    }
}
