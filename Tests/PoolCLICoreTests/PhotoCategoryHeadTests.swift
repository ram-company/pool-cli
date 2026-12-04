import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import SearchEngineKit
import Testing
@_spi(PoolCLI) import PoolCategoriesHead
@_spi(PoolCLI) import PoolCategories

/// A head file over one dimension with these labels, for tests that need a real head without its weights.
func photoHeadFile(labels: [String]) throws -> Data {
    let weights = [Float16](repeating: 0, count: labels.count * 2).withUnsafeBufferPointer { Data(buffer: $0) }
    return try JSONSerialization.data(withJSONObject: ["revision": 1, "dimension": 1, "labels": labels, "weights": weights.base64EncodedString()])
}

@Suite(.hermetic) struct PhotoCategoryHeadTests {
    @Test func anUnreadableHeadIsAnIOErrorAndAFailedDownloadAModelOne() {
        #expect(throws: CategoryError.self) { try PhotoCategoryHead(json: Data("{}".utf8)) }
        #expect(PoolError(CategoryError.unreadable("x")).code == "io")
        #expect(PoolError(CategoryError.downloadFailed("offline")) == .model(.downloadFailed("offline")))
        #expect(PoolError(CategoryError.cancelled) == .cancelled)
    }

    /// The photo head joins albums by the same numbers as the engine's screenshot labels.
    @Test func theAlbumGateIsTheEngines() {
        let engine = CategoryGroupingOptions.default
        #expect(CategoryGate.standard == CategoryGate(
            minimumConfidence: engine.minimumConfidence, minimumMargin: engine.minimumMargin, excludedCategories: engine.excludedCategories,
        ))
    }

    @Test func theHeadsScreenshotCategoryIsTheInterfaces() {
        #expect(PhotoCategoryHead.screenshot == CategoryLabel.screenshot)
    }
}
