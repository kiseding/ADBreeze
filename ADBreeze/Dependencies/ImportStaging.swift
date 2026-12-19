import Foundation

/// Owns only a UIDocumentPicker `asCopy: true` result, never an in-place URL.
/// A rejected action or cancellation before the upload starts also releases it.
final class ImportedAPK: Sendable {
    let url: URL

    enum ImportError: LocalizedError {
        case invalidPackage
        var errorDescription: String? { String(localized: "Choose an .apk file.") }
    }

    init(pickerCopy: URL) throws {
        guard pickerCopy.isFileURL else { throw ImportError.invalidPackage }
        let files = FileManager.default
        let inbox = files.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Inbox", isDirectory: true)
        let path = pickerCopy.resolvingSymlinksInPath().path
        let isImportedCopy = [files.temporaryDirectory, inbox].compactMap { $0 }.contains {
            path.hasPrefix($0.resolvingSymlinksInPath().path + "/")
        }
        // Leave unexpected provider URLs in place, even on validation failure.
        guard isImportedCopy else {
            guard pickerCopy.pathExtension.lowercased() == "apk" else { throw ImportError.invalidPackage }
            url = try ImportStaging.copySecurityScopedFile(pickerCopy)
            return
        }
        let values = try pickerCopy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw ImportError.invalidPackage
        }
        do {
            guard pickerCopy.pathExtension.lowercased() == "apk" else { throw ImportError.invalidPackage }
            url = try ImportStaging.stage(pickerCopy, using: files.moveItem(at:to:))
        } catch {
            // The system already imported this file into the app's inbox.
            try? files.removeItem(at: pickerCopy)
            throw error
        }
    }

    func remove() { ImportStaging.removeCopy(url) }
    deinit { remove() }
}

enum ImportStaging {
    private static var root: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("iadb-import", isDirectory: true)
    }

    static func copySecurityScopedFile(_ url: URL) throws -> URL {
        try Task.checkCancellation()
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return try stage(url, using: FileManager.default.copyItem(at:to:))
    }

    fileprivate static func stage(_ url: URL, using transfer: (URL, URL) throws -> Void) throws -> URL {
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try transfer(url, destination)
            try Task.checkCancellation()
            return destination
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    static func removeCopy(_ url: URL) {
        let folder = url.standardizedFileURL.deletingLastPathComponent()
        guard UUID(uuidString: folder.lastPathComponent) != nil,
              folder.deletingLastPathComponent().path == root.standardizedFileURL.path else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    static func downloadDestination(named fileName: String) throws -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        let cleaned = fileName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let base = ["", ".", ".."].contains(cleaned) ? "download" : cleaned
        let stem = (base as NSString).deletingPathExtension
        let ext = (base as NSString).pathExtension
        var candidate = documents.appendingPathComponent(base)
        var index = 1
        while FileManager.default.fileExists(atPath: candidate.path) {
            let unique = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            candidate = documents.appendingPathComponent(unique)
            index += 1
        }
        return candidate
    }
}
