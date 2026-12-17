import Foundation

/// Represents a file/directory on the Android device
struct FileEntry: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let permissions: String
    let owner: String
    let group: String
    let size: String
    let date: String
    let time: String
    let isDirectory: Bool
    let isSymlink: Bool
    let symlinkTarget: String?
    let fullPath: String

    /// The directory listing does not expose whether a symlink target is a directory.
    /// Allow opening links optimistically; a link to a regular file remains
    /// available through its context actions if directory loading fails.
    var isNavigableDirectory: Bool { isDirectory || isSymlink }

    var isAPK: Bool {
        !isDirectory && name.lowercased().hasSuffix(".apk")
    }

}

enum FileSort: String, CaseIterable {
    case name = "Name"
    case newest = "Newest first"
    case largest = "Largest first"

    func ordered(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { lhs, rhs in
            if lhs.isNavigableDirectory != rhs.isNavigableDirectory { return lhs.isNavigableDirectory }
            switch self {
            case .newest:
                // SYNC timestamps are split ISO 8601 UTC values.
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                if lhs.time != rhs.time { return lhs.time > rhs.time }
            case .largest where !lhs.isNavigableDirectory:
                let left = UInt64(lhs.size) ?? 0
                let right = UInt64(rhs.size) ?? 0
                if left != right { return left > right }
            default: break
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
