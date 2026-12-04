import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolSourcesTesting
import Synchronization
import Testing

@Suite(.hermetic) struct RunJobTests {
    let indexer: Indexer

    init() throws {
        indexer = Indexer(store: try PhotoStore(url: temporaryURL("job"), signature: "test"), embedding: EmbeddingService(model: .siglip2))
    }

    /// Rows 1 to `count`, four to a page.
    private func rows(_ count: Int64, after cursor: Int64) -> (items: [(rowID: Int64, item: Int64)], last: Int64?) {
        let page = Array((cursor + 1...max(cursor + 1, count)).prefix(4)).filter { $0 <= count }
        return (page.map { ($0, $0) }, page.last)
    }

    @Test func answersInHandAreSavedBeforeAFailureLeaves() async throws {
        var saved = [Int64]()
        let error = await #expect(throws: IndexingError<PoolError>.self) {
            try await indexer.runJob(
                width: 1, batch: 3,
                page: { cursor throws(IndexError) in rows(10, after: cursor) },
                work: { (row: Int64) -> Result<Int64, PoolError>? in row == 2 ? nil : row == 7 ? .failure(.io("x")) : .success(row) },
                save: { answers throws(IndexError) in saved += answers.map(\.rowID) },
            )
        }
        #expect(error == .failed(.io("x")))
        #expect(saved == [1, 3, 4, 5, 6])
    }

    @Test func aPageOfUnreadablePhotosDoesNotStopTheJob() async throws {
        var saved = [Int64]()
        let unreadable = try await indexer.runJob(
            width: 1, batch: 3,
            page: { cursor throws(IndexError) in rows(6, after: cursor) },
            work: { (row: Int64) -> Result<Int64, PoolError>? in row <= 4 ? nil : .success(row) },
            save: { answers throws(IndexError) in saved += answers.map(\.rowID) },
        )
        #expect(unreadable == 4)
        #expect(saved == [5, 6])
    }

    @Test func aPageWithNothingInsideTheJobsRegionDoesNotEndTheJob() async throws {
        var saved = [Int64]()
        _ = try await indexer.runJob(
            width: 1, batch: 3,
            page: { cursor throws(IndexError) in
                let page = rows(6, after: cursor)
                return (page.items.filter { $0.rowID > 4 }, page.last)
            },
            work: { (row: Int64) -> Result<Int64, PoolError>? in .success(row) },
            save: { answers throws(IndexError) in saved += answers.map(\.rowID) },
        )
        #expect(saved == [5, 6])
    }

    @Test func aJobLeavesOutOtherSourcesAndPhotosInTheCornersOfAnAreasBox() throws {
        let folder = InMemoryAssetSource(id: "folder:/memory")
        var query = PhotoQuery()
        query.sources = ["photos"]
        #expect(Indexer.scope(query, to: folder) == nil)
        query.sources = [folder.id]
        #expect(Indexer.scope(query, to: folder)?.sources == [folder.id])

        var centre = record("centre", source: folder.id), corner = record("corner", source: folder.id)
        centre.location = Coordinate(latitude: 0, longitude: 0)
        corner.location = Coordinate(latitude: 0.0012, longitude: 0.0012)
        _ = try indexer.store.sync([centre, corner], source: folder.id)
        query.areas = [Area(shape: .circle(center: Coordinate(latitude: 0, longitude: 0), radius: 150))]
        let pending = try indexer.store.pendingText(query, after: 0, limit: 10)
        #expect(pending.map(\.record.id) == ["centre", "corner"])
        #expect(pending.filter { query.containsRegion($0.record) }.map(\.record.id) == ["centre"])
    }
}

@Suite(.hermetic, .timeLimit(.minutes(1))) struct SubprocessTests {
    @Test func everythingTheChildWroteArrivesIncludingALastLineWithoutANewline() async throws {
        let lines = Mutex<[String]>([])
        let result = try await Subprocess.run(URL(filePath: "/bin/sh"), ["-c", #"printf 'out'; printf 'first\nlast' >&2"#]) { line in
            lines.withLock { $0.append(line) }
        }
        #expect(result.status == 0)
        #expect(String(decoding: result.output, as: UTF8.self) == "out")
        #expect(lines.withLock { $0 } == ["first", "last"])
    }
}
