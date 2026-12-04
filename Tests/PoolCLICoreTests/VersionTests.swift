import Foundation
@_spi(PoolCLI) import PoolCLICore
import Testing

@Suite(.hermetic) struct VersionTests {
    @Test func theReaderTakesTheVersionFromTheEmbeddedInfoPlist() throws {
        let plist = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Sources/pool/Info.plist")
        let info = try #require(try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any])
        let version = try #require(ToolVersion.read(info))
        #expect(version == info["CFBundleShortVersionString"] as? String)
        #expect(ToolVersion.read(nil) == nil)
        #expect(ToolVersion.read(["CFBundleShortVersionString": ""]) == nil)
    }
}
