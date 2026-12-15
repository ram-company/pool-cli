import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
import UniformTypeIdentifiers

/// The passes of `pool index --watch` over an index whose sources change between them.
@Suite(.hermetic) struct IndexPassesTests {
    let index: URL
    let store: PhotoStore
    let indexer: Indexer

    init() throws {
        index = temporaryURL("passes")
        store = try PhotoStore(url: index, signature: "test")
        indexer = Indexer(store: store, embedding: EmbeddingService(model: .siglip2, backend: ColorBackend()))
    }

    /// A folder holding one image named after it, kept as a source of the index.
    func source(_ name: String) throws -> FolderSource {
        let root = temporaryURL("passes-\(name)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try IndexPassTests.write(red: 255, green: 0, blue: 0, to: root.appending(path: "\(name).png"), type: .png)
        let source = try FolderSource(root: root)
        try store.addSource(source.id)
        return source
    }

    func pass(_ passes: IndexPasses) async throws -> IndexSummary {
        try await passes.run(waiting: false) { sources throws(PoolError) in
            try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.update(sources: sources) }
        }
    }

    /// The files the index holds, by name.
    func indexed() throws -> Set<String> {
        var names = Set<String>()
        try store.scan(PhotoQuery(), withVectors: false) { record, _ in names.insert(URL(filePath: record.id).lastPathComponent) }
        return names
    }

    @Test func aSourceRemovedBetweenTwoPassesStaysGoneAndOneAddedIsRead() async throws {
        let (a, b) = (try source("a"), try source("b"))
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil, every: .milliseconds(10))
        _ = try await pass(passes)
        #expect(try indexed() == ["a.png", "b.png"])

        #expect(try store.removeSource(b.id) == 1)
        let c = try source("c")
        #expect(try await passes.another())
        let next = try await pass(passes)
        #expect(Set(next.sync.keys) == [a.id, c.id])
        #expect(try indexed() == ["a.png", "c.png"])
        #expect(try store.sources() == [a.id, c.id])
    }

    /// `pool index` gives an index without a source the Photos library once, as it starts; a pass never does.
    @Test func aWatcherWhoseLastSourceWasRemovedBringsNothingBack() async throws {
        let a = try source("a")
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil, every: .milliseconds(10))
        _ = try await pass(passes)
        #expect(try store.removeSource(a.id) == 1)
        #expect(try await pass(passes).sync.isEmpty)
        #expect(try store.sources().isEmpty)
        #expect(try indexed().isEmpty)
    }

    /// Between passes the lock is free, so `pool sources remove` and another `pool index` get their turn.
    @Test func theIndexLockIsHeldForAPassAndFreeAfterIt() async throws {
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil)
        let holder = try await passes.run(waiting: false) { _ in IndexLock.holder(for: index) }
        #expect(holder == getpid())
        #expect(IndexLock.holder(for: index) == nil)
    }

    @Test func withoutAnIntervalThereIsOnePassAndAStoppedWaitIsCancelled() async throws {
        #expect(try await IndexPasses(store: store, index: index, photoLibrary: nil).another() == false)
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil, every: .seconds(3600))
        let wait = Task { try await passes.another() }
        wait.cancel()
        await #expect(throws: PoolError.cancelled) { try await wait.value }
    }
}
