public import CoreGraphics
internal import CoreText
public import Foundation
internal import ImageIO
internal import UniformTypeIdentifiers
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolSources
@_spi(PoolCLI) import PoolKit

public enum Images: Sendable {
    public static let maximumSheetCount = 48

    /// Up to 48 thumbnails labelled with their position in `ids`, for a vision model to review at once.
    /// `labels` replace the default "position date" captions; `moments` show a video's frame at that time.
    @_spi(PoolCLI) public static func contactSheet(
        ids: [String],
        store: PhotoStore,
        to url: URL,
        cell: Int = 320,
        labels: [String]? = nil,
        moments: [String: Duration] = [:],
    ) async throws(PoolError) {
        let ids = Array(ids.prefix(maximumSheetCount))
        guard !ids.isEmpty else { throw .notFound([]) }
        let records = try fromIndex { () throws(IndexError) in try store.records(ids: ids) }
        let missing = Set(ids).subtracting(records.map(\.id))
        guard missing.isEmpty else { throw .notFound(missing.sorted()) }
        let dates = Dictionary(records.map { ($0.id, $0.creationDate) }, uniquingKeysWith: { first, _ in first })
        let images = try await loadAll(records, longSide: CGFloat(cell), moments: moments)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        try sheet(ids.enumerated().map { index, id in
            let date = dates[id].flatMap { $0 }.map(formatter.string(from:)) ?? "no date"
            return (images[id], labels.flatMap { index < $0.count ? $0[index] : nil } ?? "\(index + 1)  \(date)")
        }, to: url, cell: cell)
    }

    /// Up to 48 faces as upright crops with a margin, each under its caption, for a person or a
    /// vision model to say who they are. A face whose photo cannot be loaded leaves its cell grey.
    @_spi(PoolCLI) public static func faceSheet(_ faces: [(face: FaceRecord, caption: String)], store: PhotoStore, to url: URL, cell: Int = 240) async throws(PoolError) {
        let faces = Array(faces.prefix(maximumSheetCount))
        guard !faces.isEmpty else { throw .notFound([]) }
        try sheet(try await portraits(of: faces.map(\.face), store: store, side: cell).enumerated().map { ($1, faces[$0].caption) }, to: url, cell: cell)
    }

    /// Each face cut out of its photo, in order; nil where the photo could not be loaded.
    @_spi(PoolCLI) public static func portraits(of faces: [FaceRecord], store: PhotoStore, side: Int) async throws(PoolError) -> [CGImage?] {
        portraits(of: faces, from: try await facePhotos(of: faces, store: store), side: side)
    }

    /// The photos these faces are in, by photo id. With `localOnly`, only what this Mac has, so a
    /// screen can show most faces at once and fetch the rest behind them.
    @_spi(PoolCLI) public static func facePhotos(of faces: [FaceRecord], store: PhotoStore, localOnly: Bool = false) async throws(PoolError) -> [String: CGImage] {
        let records = try fromIndex { () throws(IndexError) in try store.records(ids: Array(Set(faces.map(\.photo)))) }
        // Enough of the photo that a face a tenth of the frame fills its cell.
        return try await loadAll(records, longSide: 1600, moments: [:], localOnly: localOnly)
    }

    /// With `inside`, each cut stays within its photo, for tiles shown with nothing around them.
    public static func portraits(of faces: [FaceRecord], from photos: [String: CGImage], side: Int, inside: Bool = false) -> [CGImage?] {
        faces.map { face in photos[face.photo].flatMap { FacePoints.portrait(of: $0, box: face.box, side: side, inside: inside) } }
    }

    /// Labelled cells on one dark sheet, written as a JPEG.
    public static func sheet(_ cells: [(image: CGImage?, caption: String)], to url: URL, cell: Int) throws(PoolError) {
        let count = cells.count
        let columns = min(count, count <= 4 ? count : count <= 16 ? 4 : 8)
        let rows = (count + columns - 1) / columns
        let label = 28, gap = 6
        let width = columns * cell + (columns + 1) * gap
        let height = rows * (cell + label) + (rows + 1) * gap
        guard count > 0, let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
        ) else { throw .io("Could not create the contact sheet") }
        context.setFillColor(CGColor(gray: 0.08, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for (index, entry) in cells.enumerated() {
            let column = index % columns, row = index / columns
            let x = gap + column * (cell + gap)
            let top = height - gap - row * (cell + label + gap)
            let frame = CGRect(x: x, y: top - cell, width: cell, height: cell)
            if let image = entry.image {
                context.draw(image, in: aspectFit(CGSize(width: image.width, height: image.height), in: frame))
            } else {
                context.setFillColor(CGColor(gray: 0.2, alpha: 1))
                context.fill(frame)
            }
            draw(entry.caption, at: CGPoint(x: x + 4, y: top - cell - label + 8), in: context)
        }
        guard let sheet = context.makeImage() else { throw .io("Could not render the contact sheet") }
        try writeJPEG(sheet, to: url, quality: 0.8)
    }

    /// What an export wrote, and each photo it could not load with why.
    public struct Export: Sendable, Hashable, Encodable {
        public struct File: Sendable, Hashable, Encodable {
            public var id: String
            public var path: String
        }

        public struct Failure: Sendable, Hashable, Encodable {
            public var id: String
            public var code: String
            public var message: String
        }

        public var files = [File]()
        public var failed = [Failure]()
    }

    /// A photo only in iCloud downloads first, and one after another a slow batch outlasts its caller.
    static let exportsAtOnce = 8

    /// A JPEG of each photo, a video by its poster frame. A photo that cannot be loaded is reported and
    /// the rest go on; an export that wrote nothing throws with the reasons. With `onThisMacOnly`, a
    /// photo only in iCloud is reported as `image.not_on_this_mac` instead of downloaded.
    @_spi(PoolCLI) public static func export(
        ids: [String],
        store: PhotoStore,
        to directory: URL,
        longSide: Int,
        onThisMacOnly: Bool = false,
        progress: @Sendable (Int, Int) -> Void = { _, _ in },
    ) async throws(PoolError) -> Export {
        let records = try fromIndex { () throws(IndexError) in try store.records(ids: ids) }
        let missing = Set(ids).subtracting(records.map(\.id))
        guard missing.isEmpty else { throw .notFound(Array(missing).sorted()) }
        return try await export(
            records, sources: try resolveSources(for: records), to: directory, longSide: longSide, onThisMacOnly: onThisMacOnly, progress: progress,
        )
    }

    static func export(
        _ records: [PhotoRecord],
        sources: [String: any AssetSource],
        to directory: URL,
        longSide: Int,
        onThisMacOnly: Bool,
        progress: @Sendable (Int, Int) -> Void,
    ) async throws(PoolError) -> Export {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw .io(error.localizedDescription)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        let write: (CGImage, PhotoRecord) throws(PoolError) -> Export.File = { image, record throws(PoolError) in
            let stem = record.creationDate.map(formatter.string(from:)) ?? "undated"
            // PhotoKit ids are `UUID/L0/001`: the UUID is the unique part. Files keep their own name.
            let short = record.source == PhotoLibrarySource.sourceID
                ? String(record.id.prefix(8))
                : URL(filePath: record.id).deletingPathExtension().lastPathComponent
            // Named when it is written, so a file that appeared while the photo loaded is seen.
            var url = directory.appending(path: "\(stem)_\(short).jpg")
            var copy = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = directory.appending(path: "\(stem)_\(short)-\(copy).jpg")
                copy += 1
            }
            try writeJPEG(image, to: url, quality: 0.9)
            return Export.File(id: record.id, path: url.path)
        }

        // Loads run a few at once; files are written here, one at a time, as each arrives.
        var files = [(index: Int, file: Export.File)](), failed = [(index: Int, failure: Export.Failure)]()
        let stopped: PoolError? = await withTaskGroup(of: (Int, Result<CGImage, ImageFailure>).self) { group in
            var waiting = records.enumerated().makeIterator()
            func startNext() {
                guard let (index, record) = waiting.next() else { return }
                let source = sources[record.source]
                // Swift 6.4.2 -O gave every task index 0 when this typed `do`/`catch` sat inside the task.
                group.addTask { (index, await image(of: record, from: source, longSide: CGFloat(longSide), onThisMacOnly: onThisMacOnly)) }
            }
            for _ in 0..<exportsAtOnce { startNext() }
            for await (index, result) in group {
                var cancelled = Task.isCancelled
                if case .failure(.cancelled) = result { cancelled = true }
                guard !cancelled else {
                    group.cancelAll()
                    return .cancelled
                }
                switch result {
                case .failure(let failure):
                    failed.append((index, .init(id: records[index].id, code: failure.code, message: failure.message)))
                case .success(let image):
                    do throws(PoolError) {
                        files.append((index, try write(image, records[index])))
                    } catch {
                        group.cancelAll()
                        return error
                    }
                }
                progress(files.count + failed.count, records.count)
                startNext()
            }
            return Task.isCancelled ? .cancelled : nil
        }
        if let stopped { throw stopped }
        let export = Export(
            files: files.sorted { $0.index < $1.index }.map(\.file), failed: failed.sorted { $0.index < $1.index }.map(\.failure),
        )
        guard export.failed.isEmpty || !export.files.isEmpty else {
            if let stuck = export.failed.first(where: { $0.code == "source.not_answering" }), export.failed.allSatisfy({ $0.code == stuck.code }) {
                throw .notAnswering(URL(filePath: stuck.id).deletingLastPathComponent().path)
            }
            throw .io(summary(of: export.failed))
        }
        return export
    }

    /// With `onThisMacOnly`, what this Mac holds: nothing is fetched from a remote store.
    private static func image(
        of record: PhotoRecord, from source: (any AssetSource)?, longSide: CGFloat, onThisMacOnly: Bool,
    ) async -> Result<CGImage, ImageFailure> {
        guard let source else { return .failure(.missing) }
        do throws(ImageFailure) {
            return .success(onThisMacOnly
                ? try await source.onDeviceImage(for: record, longSide: longSide)
                : try await source.image(for: record, longSide: longSide))
        } catch {
            return .failure(error)
        }
    }

    /// One sentence for an export that wrote nothing: each reason once, with how many photos it stopped.
    private static func summary(of failed: [Export.Failure]) -> String {
        if failed.count == 1 { return "Could not load \(failed[0].id): \(failed[0].message)" }
        let reasons = Dictionary(grouping: failed, by: \.message).map { (message: $0.key, count: $0.value.count) }
            .sorted { ($0.count, $1.message) > ($1.count, $0.message) }
        return "Could not load any of the \(failed.count) photos: " + reasons.map { "\($0.count) × \($0.message)" }.joined(separator: " ")
    }

    private static func resolveSources(for records: [PhotoRecord]) throws(PoolError) -> [String: any AssetSource] {
        var sources = [String: any AssetSource]()
        do throws(SourceError) {
            for id in Set(records.map(\.source)) {
                // Viewing and exporting read PhotoKit's public API only.
                let source = try AssetSources.source(id: id, photoLibrary: PhotoLibrarySource())
                try source.requireAccess()
                sources[id] = source
            }
        } catch {
            throw PoolError(error)
        }
        return sources
    }

    public static func loadAll(
        _ records: [PhotoRecord],
        longSide: CGFloat,
        moments: [String: Duration],
        localOnly: Bool = false,
    ) async throws(PoolError) -> [String: CGImage] {
        let sources = try resolveSources(for: records)
        let images = await withTaskGroup(of: (String, CGImage?).self) { group in
            for record in records {
                let source = sources[record.source]
                let moment = moments[record.id]
                group.addTask {
                    if let moment, record.kind == .video, let frame = await source?.videoFrame(for: record, at: moment, longSide: longSide) {
                        return (record.id, frame)
                    }
                    if localOnly { return (record.id, await source?.localImage(for: record, longSide: longSide)) }
                    return (record.id, try? await source?.image(for: record, longSide: longSide))
                }
            }
            var images = [String: CGImage]()
            for await (id, image) in group { images[id] = image }
            return images
        }
        // A load a stop cut short is missing, not unloadable: what was asked for is not all here.
        guard !Task.isCancelled else { throw .cancelled }
        return images
    }

    private static func aspectFit(_ size: CGSize, in frame: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0 else { return frame }
        let scale = min(frame.width / size.width, frame.height / size.height)
        let fitted = CGSize(width: size.width * scale, height: size.height * scale)
        return CGRect(x: frame.midX - fitted.width / 2, y: frame.midY - fitted.height / 2, width: fitted.width, height: fitted.height)
    }

    private static func draw(_ text: String, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 16, nil)
        let attributes = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary
        guard let string = CFAttributedStringCreate(nil, text as CFString, attributes) else { return }
        context.textPosition = point
        CTLineDraw(CTLineCreateWithAttributedString(string), context)
    }

    /// The picture as PNG bytes, for a terminal that shows images.
    public static func pngData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    static func jpegData(_ image: CGImage, quality: Double) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Encodes in memory and writes atomically: a file or link already at `url` is replaced, never written through.
    private static func writeJPEG(_ image: CGImage, to url: URL, quality: Double) throws(PoolError) {
        guard let data = jpegData(image, quality: quality) else { throw .io("Could not encode \(url.lastPathComponent)") }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            throw .io("Could not write \(url.path): \(error.localizedDescription)")
        }
    }
}
