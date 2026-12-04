import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct FolderSourceTests {
    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(path: "pool-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appending(path: "nested"), withIntermediateDirectories: true)
    }

    @Test func rejectsAFileAsTheRoot() throws {
        let file = root.appending(path: "file.txt")
        try Data().write(to: file)
        let error = #expect(throws: SourceError.self) { try FolderSource(root: file) }
        #expect(error.map(PoolError.init)?.code == "io")
    }
}
