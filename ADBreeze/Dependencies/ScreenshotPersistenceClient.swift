import ComposableArchitecture
import Foundation

let screenshotStorageByteLimit = 100 * 1024 * 1024

struct PersistedScreenshotEntry: Equatable, Codable, Sendable {
    var id: UUID
    var timestamp: Date
    var fileName: String
    var originDeviceID: String
    var originDeviceName: String?
    var pixelWidth: Int
    var pixelHeight: Int
    var byteCount: Int
}

struct ScreenshotEntry: Identifiable, Equatable, Sendable {
    let metadata: PersistedScreenshotEntry
    let url: URL
    var id: UUID { metadata.id }
    var deviceName: String? { metadata.originDeviceName }
    var timestamp: Date { metadata.timestamp }
}

struct ScreenshotPersistenceClient: Sendable {
    var load: @Sendable () throws -> [ScreenshotEntry]
    var save: @Sendable (_ metadata: [PersistedScreenshotEntry], _ newFiles: [UUID: Data]) throws -> [ScreenshotEntry]
    var clear: @Sendable () throws -> Void
}

struct ScreenshotFileStore: Sendable {
    private static let metadataFileName = "screenshots.json"
    let directoryURL: URL

    private var metadataURL: URL { directoryURL.appendingPathComponent(Self.metadataFileName) }

    func load() throws -> [ScreenshotEntry] {
        guard FileManager.default.fileExists(atPath: metadataURL.path) else {
            return []
        }
        let metadata = try JSONDecoder().decode(
            [PersistedScreenshotEntry].self,
            from: Data(contentsOf: metadataURL)
        )
        try Self.validateMetadata(metadata)

        let entries = metadata.map(entryForMetadata)
        for entry in entries {
            try validateFile(entry)
        }
        return entries.sorted { $0.timestamp > $1.timestamp }
    }

    private func entryForMetadata(_ metadata: PersistedScreenshotEntry) -> ScreenshotEntry {
        ScreenshotEntry(metadata: metadata, url: directoryURL.appendingPathComponent(metadata.fileName))
    }

    private func validateFile(_ entry: ScreenshotEntry) throws {
        let values = try entry.url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize == entry.metadata.byteCount else { throw CocoaError(.fileReadCorruptFile) }
    }

    @discardableResult
    func save(_ metadata: [PersistedScreenshotEntry], _ newFiles: [UUID: Data]) throws -> [ScreenshotEntry] {
        try Self.validateMetadata(metadata)
        guard Set(newFiles.keys).isSubset(of: Set(metadata.map(\.id))) else {
            throw CocoaError(.fileWriteUnknown)
        }

        let manager = FileManager.default
        try manager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let entries = metadata.map(entryForMetadata)
        // Published images are immutable. A failed write can only leave new,
        // unreferenced files and must never overwrite an existing capture.
        var created: [URL] = []
        var committed = false
        defer {
            if !committed {
                for url in created { try? manager.removeItem(at: url) }
            }
        }
        for entry in entries {
            if let data = newFiles[entry.id] {
                guard data.count == entry.metadata.byteCount else { throw CocoaError(.fileWriteUnknown) }
                try data.write(to: entry.url, options: .withoutOverwriting)
                created.append(entry.url)
            } else {
                try validateFile(entry)
            }
        }
        try JSONEncoder().encode(metadata).write(to: metadataURL, options: .atomic)
        committed = true
        removeUnreferencedImages(keeping: metadata)
        return entries
    }

    // Sweep only app-generated UUID filenames. A crash between the index commit
    // and deletion is harmless and the next successful save reclaims the image.
    private func removeUnreferencedImages(keeping metadata: [PersistedScreenshotEntry]) {
        let manager = FileManager.default
        let retained = Set(metadata.map { $0.fileName.lowercased() })
        guard let files = try? manager.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension.lowercased() == "png" {
            guard !retained.contains(url.lastPathComponent.lowercased()),
                  UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            try? manager.removeItem(at: url)
        }
    }

    func clear() throws {
        guard FileManager.default.fileExists(atPath: directoryURL.path) else { return }
        try FileManager.default.removeItem(at: directoryURL)
    }

    private static func validateMetadata(_ metadata: [PersistedScreenshotEntry]) throws {
        guard Set(metadata.map(\.id)).count == metadata.count,
              Set(metadata.map { $0.fileName.lowercased() }).count == metadata.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var remaining = screenshotStorageByteLimit
        for entry in metadata {
            guard entry.fileName.lowercased().hasSuffix(".png"), !entry.fileName.contains("\0"),
                  entry.fileName == (entry.fileName as NSString).lastPathComponent,
                  (0...remaining).contains(entry.byteCount) else { throw CocoaError(.fileReadCorruptFile) }
            remaining -= entry.byteCount
        }
    }
}

extension ScreenshotPersistenceClient: DependencyKey {
    static var liveValue: Self {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iADB/Screenshots", isDirectory: true)
        let store = ScreenshotFileStore(directoryURL: directory)
        return Self(
            load: { try store.load() },
            save: { try store.save($0, $1) },
            clear: { try store.clear() }
        )
    }

    static var testValue: Self {
        Self(
            load: unimplemented("ScreenshotPersistenceClient.load"),
            save: unimplemented("ScreenshotPersistenceClient.save"),
            clear: unimplemented("ScreenshotPersistenceClient.clear")
        )
    }
}

extension DependencyValues {
    var screenshotPersistenceClient: ScreenshotPersistenceClient {
        get { self[ScreenshotPersistenceClient.self] }
        set { self[ScreenshotPersistenceClient.self] = newValue }
    }
}
