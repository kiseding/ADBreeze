enum AppVersion {
    /// Match the short release tag when the patch component is zero.
    static func display(_ version: String) -> String {
        let parts = version.split(separator: ".")
        if parts.count == 3, parts[2] == "0" {
            return "v\(parts[0]).\(parts[1])"
        }
        return "v\(version)"
    }
}
