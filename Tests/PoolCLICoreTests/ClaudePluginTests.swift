import Foundation
import Testing

@Suite(.hermetic) struct ClaudePluginTests {
    private let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func json(_ path: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: path))) as? [String: Any])
    }

    @Test func thePluginVersionIsTheToolVersion() throws {
        let info = try #require(try PropertyListSerialization.propertyList(
            from: Data(contentsOf: root.appending(path: "Sources/pool/Info.plist")), format: nil) as? [String: Any])
        let plugin = try json("claude-plugin/.claude-plugin/plugin.json")
        #expect(plugin["version"] as? String == info["CFBundleShortVersionString"] as? String)
    }

    @Test func theMarketplaceListsThePluginFolderAndLeavesItsManifestInCharge() throws {
        let entries = try #require(try json(".claude-plugin/marketplace.json")["plugins"] as? [[String: Any]])
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry["source"] as? String == "./claude-plugin")
        #expect(entry["version"] == nil)
        #expect(entry["name"] as? String == (try json("claude-plugin/.claude-plugin/plugin.json"))["name"] as? String)
    }
}
