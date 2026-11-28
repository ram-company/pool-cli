import Foundation
@testable import PoolCLICore
import Testing

@Suite(.hermetic) struct ExportTests {
    let root = temporaryURL("export")
    let out = temporaryURL("export-out")

    /// A folder of three photos in an index, with `gone` deleted from the folder afterwards.
    private func indexed(removing gone: [String]) async throws -> (store: PhotoStore, ids: [String: String]) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let jpeg = try #require(Images.jpegData(try blankImage(width: 64, height: 48), quality: 0.8))
        for name in ["a", "b", "c"] { try jpeg.write(to: root.appending(path: "\(name).jpg")) }
        let source = try FolderSource(root: root)
        let store = try PhotoStore(url: root.appending(path: "index.sqlite"), signature: "test")
        let records = try await source.assets()
        _ = try store.sync(records, source: source.id)
        for name in gone { try FileManager.default.removeItem(at: root.appending(path: "\(name).jpg")) }
        return (store, Dictionary(uniqueKeysWithValues: records.map { (URL(filePath: $0.id).deletingPathExtension().lastPathComponent, $0.id) }))
    }

    @Test func aPhotoThatCannotBeLoadedDoesNotStopTheRest() async throws {
        let (store, ids) = try await indexed(removing: ["b"])
        let export = try await Images.export(ids: ["a", "b", "c"].compactMap { ids[$0] }, store: store, to: out, longSide: 32)

        #expect(Set(export.files.map(\.id)) == [ids["a"], ids["c"]])
        #expect(export.files.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(export.failed.map(\.id) == [ids["b"]])
        #expect(export.failed.first?.code == "image.missing")
        #expect(export.failed.first?.message.isEmpty == false)
    }

    @Test func photosThatWouldShareAFileNameEachGetTheirOwn() async throws {
        let jpeg = try #require(Images.jpegData(try blankImage(width: 64, height: 48), quality: 0.8))
        let moment = Date(timeIntervalSince1970: 1_700_000_000)
        // The same name in two folders, in another case: one file to a volume that ignores case.
        for path in ["one/shot.jpg", "two/SHOT.jpg"] {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try jpeg.write(to: file)
            try FileManager.default.setAttributes([.creationDate: moment, .modificationDate: moment], ofItemAtPath: file.path)
        }
        let source = try FolderSource(root: root)
        let store = try PhotoStore(url: root.appending(path: "index.sqlite"), signature: "test")
        let records = try await source.assets()
        _ = try store.sync(records, source: source.id)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try Data("kept".utf8).write(to: out.appending(path: "note.txt"))

        let first = try await Images.export(ids: records.map(\.id), store: store, to: out, longSide: 32)
        let again = try await Images.export(ids: records.map(\.id), store: store, to: out, longSide: 32)

        let written = Set((first.files + again.files).map(\.path))
        #expect(written.count == 4)
        #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).count == 5)
    }

    @Test func aCancelledExportWritesNothingMore() async throws {
        let (store, ids) = try await indexed(removing: [])
        let out = out
        let result = await Task { () async -> Result<Images.Export, PoolError> in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(PoolError) {
                return .success(try await Images.export(ids: Array(ids.values), store: store, to: out, longSide: 32))
            } catch {
                return .failure(error)
            }
        }.value
        #expect(result == .failure(.cancelled))
        #expect((try? FileManager.default.contentsOfDirectory(atPath: out.path))?.isEmpty != false)
    }

    @Test func anExportThatWroteNothingIsAnErrorThatSaysWhy() async throws {
        let (store, ids) = try await indexed(removing: ["a", "b", "c"])
        let error = await #expect(throws: PoolError.self) {
            try await Images.export(ids: Array(ids.values), store: store, to: out, longSide: 32)
        }
        #expect(error?.code == "io")
        #expect(error?.message.contains(ImageFailure.missing.message) == true)
    }
}
