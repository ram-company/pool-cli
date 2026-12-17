import Foundation
import PoolCLICore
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

    @Test(arguments: [
        ("pool uninstall --yes", "--yes"),
        ("pool search \"a dog\" --format ids | pool delete - --yes", "--yes"),
        ("/opt/homebrew/bin/pool models install gemini-embedding-2 --accept-upload", "--accept-upload"),
        ("cd /tmp && pool models install metaclip2-b16 --accept-license", "--accept-license"),
        ("pool hide - --ask-again --yes < ids.txt", "--ask-again"),
    ])
    func theConsentHookPutsAnAgreementFlagBeforeThePerson(command: String, flag: String) throws {
        let reply = try #require(try consentHook(command))
        let output = try #require(reply["hookSpecificOutput"] as? [String: Any])
        #expect(output["hookEventName"] as? String == "PreToolUse")
        #expect(output["permissionDecision"] as? String == "ask")
        #expect((output["permissionDecisionReason"] as? String)?.contains(flag) == true)
    }

    @Test func theConsentHookKnowsEveryAgreementFlag() throws {
        for flag in Argv.agreements.sorted() {
            let reply = try consentHook("pool delete - \(flag)")
            #expect((reply?["hookSpecificOutput"] as? [String: Any])?["permissionDecision"] as? String == "ask", "\(flag)")
        }
    }

    @Test(arguments: [
        "pool search \"a dog\" --limit 12",
        "pool delete - --dry-run",
        "pool people name g12 \"Anna --yes\"",
        "swimmingpool --yes",
        "rm -rf build --yes",
    ])
    func theConsentHookLeavesEveryOtherCommandToThePermissionRules(command: String) throws {
        #expect(try consentHook(command) == nil)
    }

    private func consentHook(_ command: String) throws -> [String: Any]? {
        let process = Process()
        process.executableURL = root.appending(path: "claude-plugin/hooks/consent.sh")
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: ["tool_input": ["command": command]]))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return data.isEmpty ? nil : try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
