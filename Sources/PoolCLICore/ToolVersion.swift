import Foundation

/// pool's version, written once in `Sources/pool/Info.plist`, which the linker embeds into the binary.
public enum ToolVersion: Sendable {
    /// The version in an Info.plist, or nil when there is none.
    public static func read(_ info: [String: Any]?) -> String? {
        guard let version = info?["CFBundleShortVersionString"] as? String, !version.isEmpty else { return nil }
        return version
    }
}
