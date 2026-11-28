import CoreGraphics
import Foundation
import ImageIO
@testable import PoolCLICore
import PoolCategoriesTesting
import PoolPlacesTesting
import Testing
import UniformTypeIdentifiers

/// Each image's average colour as its vector, so a stored vector says which image it was made from.
struct ColorBackend: EmbeddingBackend {
    var imageSide: CGFloat { 64 }

    func imageEncoder(_ units: ComputeUnits) async throws(PoolError) -> any ImageEncoding<PoolError> { Encoder() }

    func embed(text: String) async throws(PoolError) -> [Float] { [0, 0, 0] }

    struct Encoder: ImageEncoding {
        var batchSize: Int { 2 }

        func embed(_ images: [CGImage]) async throws(PoolError) -> [[Float]?] { images.map(Self.color) }

        static func color(_ image: CGImage) -> [Float]? {
            var pixel = [UInt8](repeating: 0, count: 4)
            let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(
                    data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
                ) else { return false }
                context.interpolationQuality = .medium
                context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return true
            }
            return drawn ? pixel.prefix(3).map { Float($0) / 255 } : nil
        }
    }
}

/// A pass over a folder of images: what it stores for each photo and what it reports.
@Suite(.hermetic) struct IndexPassTests {
    let root: URL
    let store: PhotoStore
    let source: FolderSource

    init() throws {
        root = temporaryURL("pass-folder")
        try FileManager.default.createDirectory(at: root.appending(path: "nested"), withIntermediateDirectories: true)
        try Self.write(red: 255, green: 0, blue: 0, to: root.appending(path: "red.png"), type: .png)
        try Self.write(red: 0, green: 255, blue: 0, to: root.appending(path: "green.png"), type: .png)
        try Self.write(red: 0, green: 0, blue: 255, to: root.appending(path: "nested/blue.png"), type: .png)
        try Self.write(
            red: 128, green: 128, blue: 128, to: root.appending(path: "located.jpg"), type: .jpeg,
            properties: [kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 41.69, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 44.80, kCGImagePropertyGPSLongitudeRef: "E",
            ]],
        )
        store = try PhotoStore(url: temporaryURL("pass"), signature: "test")
        source = try FolderSource(root: root)
    }

    static func write(red: CGFloat, green: CGFloat, blue: CGFloat, to url: URL, type: UTType, properties: [CFString: Any] = [:]) throws {
        let context = try #require(CGContext(
            data: nil, width: 16, height: 12, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ))
        context.setFillColor(red: red / 255, green: green / 255, blue: blue / 255, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 12))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    var indexer: Indexer {
        Indexer(store: store, embedding: EmbeddingService(model: .siglip2, backend: ColorBackend()))
    }

    /// The stored half-float bits of each photo's vector, by file name.
    func storedVectors() throws -> [String: [UInt16]] {
        var vectors = [String: [UInt16]]()
        try store.scan(PhotoQuery(), withVectors: true) { record, vector in
            vectors[URL(filePath: record.id).lastPathComponent] = vector.map { $0.map(\.bitPattern) }
        }
        return vectors
    }

    @Test func aPassStoresEachPhotosVectorAlbumAndSummary() async throws {
        let summary = try await indexer.update(sources: [source])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let sync = String(decoding: try encoder.encode(summary.sync), as: UTF8.self)
        #expect(sync == #"{"\#(source.id)":{"deleted":0,"inserted":4,"total":4,"updated":0}}"#)
        #expect((summary.embedded, summary.failed, summary.unavailable, summary.fromLocal, summary.fromRemote) == (4, 0, 0, 4, 0))
        #expect(summary.progress == IndexProgress(total: 4, embedded: 4, failed: 0, located: 1))
        #expect(try storedVectors() == [
            "red.png": [15360, 0, 0], "green.png": [0, 15360, 0], "blue.png": [0, 0, 15360], "located.jpg": [14340, 14340, 14340],
        ])
        #expect(try store.albums().map(\.title) == ["nested"])

        let again = try await indexer.update(sources: [source])
        #expect(again.sync[source.id] == SyncSummary(inserted: 0, updated: 0, deleted: 0, total: 4))
        #expect(again.embedded == 0)
    }

    @Test func readingTextMarksEveryStillRead() async throws {
        _ = try await indexer.update(sources: [source])
        let summary = try await indexer.readText(source: source, query: PhotoQuery())
        #expect((summary.read, summary.withText, summary.unreadable) == (4, 0, 0))
        #expect(try store.textProgress() == PhotoStore.TextProgress(read: 4, withText: 0))
    }

    @Test func withoutTheScreenshotHeadNothingIsLabelled() async throws {
        _ = try await indexer.update(sources: [source])
        let head = FixedCategoryLabeler(answers: [[1, 0, 0]: label("Food")])
        #expect(try await indexer.labelCategories(screenshots: nil, photoHead: head) == 0)
        #expect(try store.categories(minimumSize: 1).isEmpty)
    }

    func label(_ category: String) -> CategoryLabel {
        CategoryLabel(category: category, inPool: true, confidence: 0.9, margin: 0.5, zeroShotCategory: nil)
    }

    /// The indexer with every collaborator handed in: the colour backend, `reader` and `places`.
    func indexer(reader: some TextReading = ColorTextReader(), places: [Places.Place] = []) -> Indexer {
        Indexer(store: store, embedding: EmbeddingService(model: .siglip2, backend: ColorBackend()), text: reader, places: FixedPlaceNames(places: places))
    }

    @Test func aPassPlacesLocatedPhotosWithTheLookupItIsHanded() async throws {
        let tbilisi = Places.Place(
            id: 611_717, name: "Tbilisi", names: ["Tbilisi", "Тбилиси"], region: "Tbilisi", countryCode: "GE", country: "Georgia",
            population: 1_049_498, coordinate: Coordinate(latitude: 41.69411, longitude: 44.83368),
        )
        _ = try await indexer(places: [tbilisi]).update(sources: [source])
        #expect(try store.places(PhotoQuery(), limit: 10).places.map { "\($0.name):\($0.count)" } == ["Tbilisi:1"])
        let located = try #require(try storedIDs()["located.jpg"])
        #expect(try store.records(ids: [located]).first?.place == "Tbilisi, Georgia")
    }

    @Test func readTextIsSavedFromTheReaderItIsHanded() async throws {
        let indexer = indexer()
        _ = try await indexer.update(sources: [source])
        let summary = try await indexer.readText(source: source, query: PhotoQuery())
        #expect((summary.read, summary.withText, summary.unreadable) == (4, 1, 0))
        let red = try #require(try storedIDs()["red.png"])
        #expect(try store.withWords(among: Array(try storedIDs().values)) == [red])
    }

    @Test func eachHeadLabelsWhatItCanAndAPageWithNothingLeftEndsThePass() async throws {
        _ = try await indexer.update(sources: [source])
        let photoHead = FixedCategoryLabeler(revision: "photo3", answers: [[1, 0, 0]: label("Food"), [0, 1, 0]: label("Screenshot")])
        let screenshots = FixedCategoryLabeler(revision: "head1|zs1", answers: [[0, 0, 1]: label("Receipt")])
        #expect(try await indexer.labelCategories(screenshots: screenshots, photoHead: photoHead) == 2)
        #expect(try store.categories(minimumSize: 1).map(\.category).sorted() == ["Food", "Receipt"])
        // The photo the photo head called a screenshot, and the grey one nobody labels, wait under this version.
        #expect(try store.pendingCategories(version: "head1|zs1|photo3", screenshotsOnly: false, limit: 10).count == 2)
    }

    @Test func aScreenshotHeadFailureReadsAsTheModelFailingToLoad() async throws {
        _ = try await indexer.update(sources: [source])
        let failing = FixedCategoryLabeler(failure: .unreadable("no head"))
        let error = await #expect(throws: PoolError.self) {
            try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.labelCategories(screenshots: failing, photoHead: FixedCategoryLabeler()) }
        }
        #expect(error == .model(.loadFailed("no head")))
    }

    @Test func aPhotoHeadFailureReadsAsAnIOError() async throws {
        _ = try await indexer.update(sources: [source])
        let failing = FixedCategoryLabeler(failure: .unreadable("gone"))
        await #expect(throws: PoolError.io("gone")) {
            try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.labelCategories(screenshots: FixedCategoryLabeler(), photoHead: failing) }
        }
    }

    /// Each file's id in the index.
    func storedIDs() throws -> [String: String] {
        var ids = [String: String]()
        try store.scan(PhotoQuery(), withVectors: false) { record, _ in ids[URL(filePath: record.id).lastPathComponent] = record.id }
        return ids
    }
}

/// Reads "menu" in a red image and nothing in any other.
struct ColorTextReader: TextReading {
    let shortSide: CGFloat = 64

    func text(in image: CGImage) async -> String? {
        ColorBackend.Encoder.color(image) == [1, 0, 0] ? "menu" : ""
    }
}

/// Place names that are always installed, from a few places.
struct FixedPlaceNames: PlaceLookupLoading {
    let places: [Places.Place]

    var isInstalled: Bool { !places.isEmpty }

    func lookup() throws(PoolError) -> any PlaceLookup { FixedPlaceLookup(places) }
}
