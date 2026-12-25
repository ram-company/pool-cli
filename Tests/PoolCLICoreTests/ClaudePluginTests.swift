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
        "pool uninstall --yes",
        "pool search \"a dog\" --format ids | pool delete - --yes",
        "/opt/homebrew/bin/pool hide --yes x",
        "cd /tmp && pool albums delete Trip --yes",
        "pool search \"a dog\" --format ids | xargs pool delete --yes",
        "POOL_DATA=/tmp/try pool uninstall --yes",
        "pool hide - \\\n  --yes < ids.txt",
        "pool uninstall --yes; echo done",
        "pool uninstall --yes&&echo done",
        "pool uninstall --yes|cat",
        "pool uninstall --yes>log 2>&1",
        "pool uninstall 2>&1 --yes",
        "echo --yes | xargs pool uninstall",
        "(pool uninstall --yes)",
        "{pool uninstall --yes}",
        "echo \"$(pool uninstall --yes)\"",
        "echo `pool uninstall --yes`",
        "pool delete $(pool search dog --format ids) --yes",
        "pool uninstall \"--yes\"",
        "pool uninstall --y'es'",
        "pool uninstall $'--yes'",
        "'/opt/homebrew/bin/pool' uninstall --yes",
        "Pool uninstall --yes",
        "env POOL_DATA=/tmp/try pool uninstall --yes;",
        "env -S 'pool uninstall --yes'",
        "bash -c \"pool uninstall --yes\"",
        "POOL_DATA=/tmp/try /bin/zsh -lc 'pool uninstall --yes'",
        "eval 'pool uninstall' --yes",
        "echo 'pool uninstall --yes' | sh",
        "bash <<< 'pool uninstall --yes'",
        "bash <<'EOF'; echo done\npool uninstall --yes\nEOF",
        "cat > run.sh <<EOF\npool uninstall --yes\nEOF\n./run.sh",
        "cat > note.txt <<EOF\ndon't\nEOF\npool uninstall --yes",
        "# don't\npool uninstall --yes",
        "python3 -c 'import subprocess; subprocess.run([\"pool\", \"uninstall\", \"--yes\"])'",
        "flag=--yes; pool uninstall $flag",
        "args=(uninstall --yes); pool \"${args[@]}\"",
        "tool=pool; $tool uninstall --yes",
        "$(which pool) uninstall --yes",
        "tool=/opt/homebrew/bin/pool\nenv POOL_DATA=/tmp/try \"$tool\" uninstall --yes;",
        "tool=/opt/homebrew/bin/pool; flag=--yes; \"$tool\" uninstall $flag",
        "bash -c 'pool delete $(pool search dog --format ids | head -3) --yes'",
        "bash -c 'pool uninstall 2>&1 --yes'",
        "bin=$(ls .build/*/release/pool | head -1); \"$bin\" uninstall --yes;",
        "for tool in pool; do $tool uninstall --yes; done",
        "pool uninstall ${force:+--yes}",
        "curl ${base}#part; pool uninstall --yes",
        "printf '#!/bin/sh\npool uninstall --yes\n' > run.sh; ./run.sh",
        "{ echo 'set -e; pool uninstall --yes --json'; } | sh",
        "pool people name g12 'Anna' && pool uninstall --yes",
    ])
    func theConsentHookPutsAnAgreementFlagBeforeThePerson(command: String) throws {
        let reply = try #require(try consentHook(command))
        let output = try #require(reply["hookSpecificOutput"] as? [String: Any])
        #expect(output["hookEventName"] as? String == "PreToolUse")
        #expect(output["permissionDecision"] as? String == "ask")
        #expect((output["permissionDecisionReason"] as? String)?.contains("--yes") == true)
    }

    @Test func theConsentHookKnowsEveryAgreementFlag() throws {
        for flag in Argv.agreements.sorted() {
            let output = try consentHook("pool delete - \(flag)")?["hookSpecificOutput"] as? [String: Any]
            #expect(output?["permissionDecision"] as? String == "ask", "\(flag)")
            #expect((output?["permissionDecisionReason"] as? String)?.contains(flag) == true, "\(flag)")
        }
    }

    @Test(arguments: [
        "pool search \"a dog\" --limit 12",
        "pool delete - --dry-run",
        "pool people name g12 \"Anna --yes\"",
        "swimmingpool --yes",
        "pool status; pool doctor 2>&1 | head -n 5",
        "pool search dog --format ids > ids.txt && wc -l ids.txt",
        "(cd /tmp && pool show \"$id\")",
        "pool search \"what does --yes do\" --limit 12",
        "bash -c 'pool status'",
        "flag='--yes'; tool=pool; $tool status",
        "bash -c 'cat pool.json; npx --yes serve'",
        "grep -rn -- '--yes' Sources/pool",
        "pool uninstall --help | grep -- '--yes'",
        "pool help \"$name\" | grep -- \"--yes\"",
        "pool search watch --not \"a screen with --yes\"",
        "git commit -m \"pool uninstall --yes asks first\"",
        "grep -rn 'pool uninstall --yes' README.md",
        "echo $((1<<2)) && pool status",
        "cat > notes.md <<'EOF'\nRun `pool uninstall --yes` last.\nEOF",
        "pool search \"it's a dog\" --not 'the --yes flag'",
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
