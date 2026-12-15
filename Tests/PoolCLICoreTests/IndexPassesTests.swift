import Foundation
import Synchronization
@_spi(PoolCLI) @testable import PoolCLICore
import PoolSourcesTesting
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
        try await passWithProblems(passes).summary
    }

    func passWithProblems(_ passes: IndexPasses) async throws -> (summary: IndexSummary, leftOut: [SourceProblem]) {
        try await passes.run(waiting: false) { sources, leftOut throws(PoolError) in
            (try await fromIndexer { () async throws(IndexingError<PoolError>) in try await indexer.update(sources: sources) }, leftOut)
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

    /// A folder replaced by a link is read as the folder the link leads to, under that folder's id.
    @Test func aFolderThatBecameALinkToARemovedOneDoesNotBringItsPhotosBack() async throws {
        let (a, b) = (try source("a"), try source("b"))
        let watcher = IndexPasses(store: store, index: index, photoLibrary: nil, every: .milliseconds(10))
        _ = try await pass(watcher)
        #expect(try store.removeSource(b.id) == 1)
        try FileManager.default.removeItem(at: a.root)
        try FileManager.default.createSymbolicLink(at: a.root, withDestinationURL: b.root)

        let (summary, leftOut) = try await passWithProblems(watcher)
        #expect(leftOut.map(\.source) == [a.id])
        #expect(leftOut.first?.message.contains(b.id) == true)
        #expect(summary.sync.isEmpty)
        #expect(try indexed() == ["a.png"])
        // A single pass has nobody to tell later, so it stops.
        await #expect(throws: PoolError.self) { try await pass(IndexPasses(store: store, index: index, photoLibrary: nil)) }
        #expect(try indexed() == ["a.png"])
    }

    /// Photos without access, as before the person answers macOS or after they take the access back.
    @Test func aWatcherGoesOnWithoutASourceItMayNotReadAndTakesItBackOnceItMay() async throws {
        let a = try source("a")
        try store.addSource(PhotoLibrarySource.sourceID)
        var library = InMemoryAssetSource(id: PhotoLibrarySource.sourceID, failure: .access(.notDetermined))
        let refused = try await passWithProblems(IndexPasses(store: store, index: index, photoLibrary: library, every: .seconds(3600)))
        #expect(refused.leftOut.map(\.code) == ["access.not_determined"])
        #expect(refused.leftOut.map(\.source) == [PhotoLibrarySource.sourceID])
        #expect(Set(refused.summary.sync.keys) == [a.id])
        #expect(try store.sources().contains(PhotoLibrarySource.sourceID))

        // `pool index` once, with nobody to try again for: the refusal is the command's answer.
        await #expect(throws: PoolError.access(.notDetermined)) { try await pass(IndexPasses(store: store, index: index, photoLibrary: library)) }

        library.failure = nil
        let granted = try await passWithProblems(IndexPasses(store: store, index: index, photoLibrary: library))
        #expect(granted.leftOut.isEmpty)
        #expect(Set(granted.summary.sync.keys) == [a.id, PhotoLibrarySource.sourceID])
    }

    /// The lock goes with the pass however it ends, or one failed pass would keep every later one out.
    @Test func aPassThatFailsGivesTheLockBackAndTheNextOneRuns() async throws {
        _ = try source("a")
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil, every: .milliseconds(10))
        await #expect(throws: PoolError.cancelled) {
            try await passes.run(waiting: false) { _, _ throws(PoolError) in throw PoolError.cancelled }
        }
        #expect(IndexLock.holder(for: index) == nil)
        _ = try await pass(passes)
        #expect(try indexed() == ["a.png"])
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
        let holder = try await passes.run(waiting: false) { _, _ in IndexLock.holder(for: index) }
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

    /// The interval counts from the end of a pass, so a pass longer than it, or a night asleep, is not followed by
    /// another straight away.
    @Test func aPassLongerThanTheIntervalIsFollowedByAWholeInterval() async throws {
        let passes = IndexPasses(store: store, index: index, photoLibrary: nil, every: .milliseconds(300))
        try await passes.run(waiting: false) { _, _ in try? await Task.sleep(for: .milliseconds(1000)) }
        let start = ContinuousClock.now
        #expect(try await passes.another())
        #expect(ContinuousClock.now - start >= .milliseconds(250))
    }

    /// A change while a pass runs is not lost: the wait after it returns at once.
    @Test(.timeLimit(.minutes(1))) func aLibraryChangeDuringAPassWakesTheWaitAfterIt() async {
        let wake = Mutex(Wake.quiet)
        #expect(wake.withLock { $0.handle(.changed) } == nil)
        await withCheckedContinuation { waiter in wake.withLock { $0.handle(.waiting(UUID(), waiter)) }?.resume() }
    }

    /// A wait cancelled before it was stored is resumed when it is, not left waiting for a change.
    @Test(.timeLimit(.minutes(1))) func aWaitCancelledBeforeItIsStoredStillEnds() async {
        let wake = Mutex(Wake.quiet)
        let id = UUID()
        #expect(wake.withLock { $0.handle(.cancelled(id)) } == nil)
        await withCheckedContinuation { waiter in wake.withLock { $0.handle(.waiting(id, waiter)) }?.resume() }
    }
}
