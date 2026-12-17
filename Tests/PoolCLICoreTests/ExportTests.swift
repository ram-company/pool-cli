import CoreGraphics
import Foundation
import ImageIO
import Synchronization
@_spi(PoolCLI) @testable import PoolCLICore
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

    @Test func eachPhotoIsWrittenAndReportedUnderItsOwnIdInTheOrderAsked() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // A width each, so a file shows which photo it holds.
        let widths = ["a": 40, "b": 60, "c": 80]
        for (name, width) in widths {
            let jpeg = try #require(Images.jpegData(try blankImage(width: width, height: 20), quality: 0.8))
            try jpeg.write(to: root.appending(path: "\(name).jpg"))
        }
        let source = try FolderSource(root: root)
        let store = try PhotoStore(url: root.appending(path: "index.sqlite"), signature: "test")
        let records = try await source.assets()
        _ = try store.sync(records, source: source.id)
        let byName = Dictionary(uniqueKeysWithValues: records.map { (URL(filePath: $0.id).deletingPathExtension().lastPathComponent, $0.id) })
        let asked = try ["c", "a", "b"].map { try #require(byName[$0]) }

        let export = try await Images.export(ids: asked, store: store, to: out, longSide: 400)

        #expect(export.files.map(\.id) == asked)
        #expect(export.failed.isEmpty)
        for (file, name) in zip(export.files, ["c", "a", "b"]) {
            #expect(URL(filePath: file.path).lastPathComponent.hasSuffix("_\(name).jpg"))
            let image = try #require(CGImageSourceCreateWithURL(URL(filePath: file.path) as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
            #expect(image.width == widths[name])
        }
    }

    @Test func sheetsLoadEachPhotoUnderItsOwnId() async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let widths = ["a": 40, "b": 60, "c": 80]
        for (name, width) in widths {
            let jpeg = try #require(Images.jpegData(try blankImage(width: width, height: 20), quality: 0.8))
            try jpeg.write(to: root.appending(path: "\(name).jpg"))
        }
        let records = try await FolderSource(root: root).assets()

        let images = try await Images.loadAll(records, longSide: 400, moments: [:])

        #expect(images.count == 3)
        for record in records {
            let name = URL(filePath: record.id).deletingPathExtension().lastPathComponent
            #expect(images[record.id]?.width == widths[name])
        }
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

    @Test func aSheetCutShortByAStopIsCancelledAndNotWritten() async throws {
        let (store, ids) = try await indexed(removing: [])
        let sheet = out.appending(path: "sheet.jpg")
        let failure = await Task { () async -> PoolError? in
            withUnsafeCurrentTask { $0?.cancel() }
            do throws(PoolError) {
                try await Images.contactSheet(ids: Array(ids.values), store: store, to: sheet)
                return nil
            } catch {
                return error
            }
        }.value
        #expect(failure == .cancelled)
        #expect(!FileManager.default.fileExists(atPath: sheet.path))
    }

    @Test func anExportThatWroteNothingIsAnErrorThatSaysWhy() async throws {
        let (store, ids) = try await indexed(removing: ["a", "b", "c"])
        let error = await #expect(throws: PoolError.self) {
            try await Images.export(ids: Array(ids.values), store: store, to: out, longSide: 32)
        }
        #expect(error?.code == "io")
        #expect(error?.message.contains(ImageFailure.missing.message) == true)
    }

    /// Photos with a remote store: `onThisMac` load without the network, `gone` not at all, the rest only by a fetch, which is counted.
    private final class CloudSource: AssetSource, Sendable {
        let id = PhotoLibrarySource.sourceID
        let onThisMac: Set<String>
        let gone: Set<String>
        let image: CGImage
        let fetched = Mutex([String]())

        init(onThisMac: Set<String>, gone: Set<String> = []) throws {
            self.onThisMac = onThisMac
            self.gone = gone
            image = try blankImage(width: 40, height: 20)
        }

        var hasRemoteStore: Bool { true }
        func requireAccess() throws(SourceError) { }
        func assets() async throws(SourceError) -> [PhotoRecord] { [] }

        func image(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
            guard !gone.contains(asset.id) else { throw .missing }
            if !onThisMac.contains(asset.id) { fetched.withLock { $0.append(asset.id) } }
            return image
        }

        func onDeviceImage(for asset: PhotoRecord, longSide: CGFloat) async throws(ImageFailure) -> CGImage {
            guard !gone.contains(asset.id) else { throw .missing }
            guard onThisMac.contains(asset.id) else { throw .notOnDevice }
            return image
        }
    }

    private let cloudIDs = ["AAAA0001-0000-4000-8000-000000000001/L0/001", "BBBB0002-0000-4000-8000-000000000002/L0/001", "CCCC0003-0000-4000-8000-000000000003/L0/001"]

    @Test func photosOnlyInICloudAreReportedNotFetchedWhenAskedToStayOnThisMac() async throws {
        let source = try CloudSource(onThisMac: [cloudIDs[0], cloudIDs[2]])
        let records = cloudIDs.map { record($0, source: source.id) }

        let export = try await Images.export(records, sources: [source.id: source], to: out, longSide: 32, onThisMacOnly: true, progress: { _, _ in })

        #expect(export.files.map(\.id) == [cloudIDs[0], cloudIDs[2]])
        #expect(export.failed.map(\.id) == [cloudIDs[1]])
        #expect(export.failed.first?.code == "image.not_on_this_mac")
        #expect(source.fetched.withLock { $0 }.isEmpty)
    }

    @Test func aPhotoGoneFromTheLibraryIsMissingNotOnlyInICloud() async throws {
        let source = try CloudSource(onThisMac: [cloudIDs[0]], gone: [cloudIDs[1]])
        let records = cloudIDs.map { record($0, source: source.id) }

        let export = try await Images.export(records, sources: [source.id: source], to: out, longSide: 32, onThisMacOnly: true, progress: { _, _ in })

        #expect(export.files.map(\.id) == [cloudIDs[0]])
        #expect(export.failed.map(\.id) == [cloudIDs[1], cloudIDs[2]])
        #expect(export.failed.map(\.code) == ["image.missing", "image.not_on_this_mac"])
        #expect(source.fetched.withLock { $0 }.isEmpty)
    }

    @Test func photosOnlyInICloudAreFetchedByDefault() async throws {
        let source = try CloudSource(onThisMac: [cloudIDs[0]])
        let records = cloudIDs.map { record($0, source: source.id) }

        let export = try await Images.export(records, sources: [source.id: source], to: out, longSide: 32, onThisMacOnly: false, progress: { _, _ in })

        #expect(export.files.map(\.id) == cloudIDs)
        #expect(Set(export.files.map { URL(filePath: $0.path).lastPathComponent }).count == 3)
        #expect(Set(source.fetched.withLock { $0 }) == [cloudIDs[1], cloudIDs[2]])
    }

    @Test func anExportWhosePhotosAreAllOnlyInICloudSaysSo() async throws {
        let source = try CloudSource(onThisMac: [])
        let records = cloudIDs.map { record($0, source: source.id) }
        let error = await #expect(throws: PoolError.self) {
            try await Images.export(records, sources: [source.id: source], to: out, longSide: 32, onThisMacOnly: true, progress: { _, _ in })
        }
        #expect(error?.message.contains(ImageFailure.notOnDevice.message) == true)
        #expect(source.fetched.withLock { $0 }.isEmpty)
    }
}
