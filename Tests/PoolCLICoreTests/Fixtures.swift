import CoreGraphics
import Foundation
@testable import PoolCLICore
import Testing

func record(_ id: String, source: String = "a", date: Date? = Date(timeIntervalSince1970: 1_000)) -> PhotoRecord {
    PhotoRecord(
        id: id, source: source, contentSignature: "1", creationDate: date, modificationDate: date, location: nil,
        kind: .photo, isScreenshot: false, isFavorite: false, pixelWidth: 10, pixelHeight: 10, duration: 0,
    )
}

func temporaryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appending(path: "pool-\(name)-\(UUID().uuidString)")
}

func blankImage(width: Int = 8, height: Int = 8) throws -> CGImage {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
    ))
    return try #require(context.makeImage())
}

extension PhotoStore {
    /// Each id's row, for writing vectors and labels to photos synced by id.
    func rowIDs() throws -> [String: Int64] {
        Dictionary(uniqueKeysWithValues: try pendingEmbeddings(after: nil, limit: 1_000).map { ($0.record.id, $0.rowID) })
    }
}
