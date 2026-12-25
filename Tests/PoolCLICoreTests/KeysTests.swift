import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct KeysTests {
    /// A keys file in a folder of its own, removed when the test ends.
    struct Folder {
        let url = FileManager.default.temporaryDirectory.appending(path: "pool-keys-\(UUID().uuidString)")
        var file: URL { url.appending(path: Keys.fileName) }

        func mode() throws -> Int {
            try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int)
        }

        func remove() { try? FileManager.default.removeItem(at: url) }
    }

    @Test func aKeyIsKeptInAFileOnlyItsOwnerReadsAndTheLastOneTakesTheFileWithIt() throws {
        let folder = Folder()
        defer { folder.remove() }
        #expect(try Keys.stored("gemini", in: folder.file) == nil)
        try Keys.change(in: folder.file) { $0["gemini"] = "one" }
        try Keys.change(in: folder.file) { $0["voyage@proxy.example"] = "two" }
        #expect(try folder.mode() == 0o600)
        // A save leaves nothing beside the file it saved.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == [Keys.fileName])
        #expect(try Keys.load(from: folder.file) == ["gemini": "one", "voyage@proxy.example": "two"])
        try Keys.change(in: folder.file) { $0["gemini"] = "three" }
        #expect(try Keys.stored("gemini", in: folder.file) == "three" && folder.mode() == 0o600)
        try Keys.change(in: folder.file) { $0["gemini"] = nil }
        #expect(try Keys.stored("gemini", in: folder.file) == nil && Keys.stored("voyage@proxy.example", in: folder.file) == "two")
        try Keys.change(in: folder.file) { $0["voyage@proxy.example"] = nil }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
    }

    @Test func removingAKeySaysWhetherOneWasStored() throws {
        let folder = Folder()
        defer { folder.remove() }
        try Keys.change(in: folder.file) { $0["gemini"] = "one" }
        #expect(try Keys.remove("gemini", config: PoolSettings(), in: folder.file))
        #expect(try !Keys.remove("gemini", config: PoolSettings(), in: folder.file))
    }

    @Test func aKeyIsRemovedAlsoWhenItsProviderMovedOrIsGone() throws {
        let folder = Folder()
        defer { folder.remove() }
        var moved = PoolSettings()
        moved.providers = [.init(id: "gemini", baseURL: URL(string: "https://proxy.example/v1")!)]
        try Keys.change(in: folder.file) { $0 = ["gemini": "one", "gemini@proxy.example": "two", "lab@lab.example": "three"] }
        // The key of the address in use goes first, then the one left from before.
        #expect(try Keys.remove("gemini", config: moved, in: folder.file))
        #expect(try Keys.load(from: folder.file).keys.sorted() == ["gemini", "lab@lab.example"])
        #expect(try Keys.remove("gemini", config: moved, in: folder.file))
        #expect(try !Keys.remove("gemini", config: moved, in: folder.file))
        #expect(try Keys.remove("lab", config: PoolSettings(), in: folder.file))
        // A provider nothing knows is still an error.
        #expect(throws: PoolError.self) { try Keys.remove("lab", config: PoolSettings(), in: folder.file) }
    }

    @Test func aFileOtherUsersCanReadIsRefusedWithItsFix() throws {
        let folder = Folder()
        defer { folder.remove() }
        try Keys.change(in: folder.file) { $0["gemini"] = "one" }
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: folder.file.path)
        let refusal = #expect(throws: PoolError.self) { try Keys.stored("gemini", in: folder.file) }
        #expect(refusal?.message.contains("chmod 600") == true && refusal?.message.contains("one") == false)
        // A change reads first, so it never rewrites a file it would not read.
        #expect(throws: PoolError.self) { try Keys.change(in: folder.file) { $0["voyage"] = "two" } }
        #expect(try folder.mode() == 0o644)
    }

    @Test func whatIsNotPoolsKeysFileIsNeverReadAsEmptyOrSavedOver() throws {
        let folder = Folder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        // Names and keys, but without the line by which pool knows its own file.
        let theirs = Data(#"{"gemini": "theirs"}"#.utf8)
        #expect(FileManager.default.createFile(atPath: folder.file.path, contents: theirs, attributes: [.posixPermissions: 0o600]))
        #expect(throws: PoolError.self) { try Keys.load(from: folder.file) }
        #expect(throws: PoolError.self) { try Keys.change(in: folder.file) { $0["gemini"] = "one" } }
        #expect(try Data(contentsOf: folder.file) == theirs)

        // A link is not followed to whatever it points at.
        try FileManager.default.removeItem(at: folder.file)
        let elsewhere = folder.url.appending(path: "elsewhere.json")
        try Keys.change(in: elsewhere) { $0["gemini"] = "one" }
        try FileManager.default.createSymbolicLink(at: folder.file, withDestinationURL: elsewhere)
        #expect(throws: PoolError.self) { try Keys.stored("gemini", in: folder.file) }
        #expect(!Keys.owns(Keys.fileName, folder.file))
    }

    @Test func accessRulesAFolderHandsDownNeverReachTheKeys() throws {
        let folder = Folder()
        defer { folder.remove() }
        try FileManager.default.createDirectory(at: folder.url, withIntermediateDirectories: true)
        try chmod(["+a", "everyone allow read,file_inherit", folder.url.path])
        try Keys.change(in: folder.file) { $0["gemini"] = "one" }
        #expect(try Keys.stored("gemini", in: folder.file) == "one")

        // A rule given to the file afterwards is refused, with its fix.
        try chmod(["+a", "everyone allow read", folder.file.path])
        let refusal = #expect(throws: PoolError.self) { try Keys.stored("gemini", in: folder.file) }
        #expect(refusal?.message.contains("chmod -N") == true)
    }

    private func chmod(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/chmod")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func theDataFolderOwnsTheKeysFileAndAnUnfinishedSaveOfIt() throws {
        let folder = Folder()
        defer { folder.remove() }
        try Keys.change(in: folder.file) { $0["gemini"] = "one" }
        let unfinished = folder.url.appending(path: "\(Keys.fileName).\(UUID().uuidString).partial")
        try FileManager.default.copyItem(at: folder.file, to: unfinished)
        for file in [folder.file, unfinished] {
            guard case .file? = PoolData.owned(file.lastPathComponent, file) else {
                Issue.record("the data folder does not own \(file.lastPathComponent)")
                continue
            }
        }
        // Another tool's file of that name is not pool's to remove.
        try Data("theirs".utf8).write(to: unfinished)
        #expect(PoolData.owned(unfinished.lastPathComponent, unfinished) == nil)
    }
}
