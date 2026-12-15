import AsyncAlgorithms
package import Foundation
import Synchronization
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolKit

/// The passes of one `pool index`: one, or with an interval one per wake-up until it is stopped. Each runs under the
/// index lock over the sources the index names once the lock is held, never over a list read earlier: `pool sources
/// remove` takes the same lock, so a source removed between two passes is gone from the next and one added is there.
/// A source that cannot be read now stops a single pass; a watcher leaves it out, with its photos as they are, says
/// so and tries it again at the next pass, since the service would only be started again to meet the same refusal.
package final class IndexPasses: Sendable {
    private let store: PhotoStore
    private let index: URL
    private let photoLibrary: (any AssetSource)?
    private let wakeups: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    /// Nil without an interval: there is one pass and nothing to wake.
    private let timer: Task<Void, Never>?
    /// Forwards the Photos library's changes while it is a source of the last pass; nil while it is not.
    private let libraryChanges = Mutex<Task<Void, Never>?>(nil)

    /// `photoLibrary` is the source returned for the Photos library's id, with the host's extras.
    package init(store: PhotoStore, index: URL = PhotoStore.defaultURL, photoLibrary: (any AssetSource)?, every interval: Duration? = nil) {
        self.store = store
        self.index = index
        self.photoLibrary = photoLibrary
        let (wakeups, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        (self.wakeups, self.wake) = (wakeups, wake)
        timer = interval.map { interval in
            Task { for await _ in AsyncTimerSequence(interval: interval, clock: .continuous) { wake.yield() } }
        }
    }

    deinit {
        timer?.cancel()
        libraryChanges.withLock { $0 }?.cancel()
    }

    /// Runs one pass with the lock held, which ends with `pass`. `waiting` waits out another indexer's pass
    /// instead of failing with `indexing.busy`. `leftOut` names the sources a watcher's pass goes without.
    package func run<Report>(
        waiting: Bool, onWait: (Int32) -> Void = { _ in },
        _ pass: (_ sources: [any AssetSource], _ leftOut: [SourceProblem]) async throws(PoolError) -> Report,
    ) async throws(PoolError) -> Report {
        let lock = try await fromIndex { () async throws(IndexError) in try await IndexLock.acquire(for: index, waiting: waiting, onWait: onWait) }
        defer { lock.release() }
        var sources = [any AssetSource]()
        var leftOut = [SourceProblem]()
        for id in try fromIndex({ () throws(IndexError) in try store.sources() }) {
            do throws(PoolError) {
                sources.append(try readable(id))
            } catch {
                guard timer != nil else { throw error }
                leftOut.append(SourceProblem(source: id, code: error.code, message: error.message, hint: error.hint))
            }
        }
        observe(sources)
        return try await pass(sources, leftOut)
    }

    /// The source stored under `id`, when it still is that source and can be read now.
    private func readable(_ id: String) throws(PoolError) -> any AssetSource {
        let source: any AssetSource
        do throws(SourceError) {
            source = try AssetSources.source(id: id, photoLibrary: photoLibrary)
            try source.requireAccess()
        } catch {
            throw PoolError(error)
        }
        // A folder replaced by a link is read as the folder it leads to, and its photos would be kept under that id.
        guard source.id == id else {
            throw .io("\(id) now leads to \(source.id), which is another source. Remove it with `pool sources remove`, and add the folder it leads to if its photos are wanted.")
        }
        return source
    }

    /// False when there is one pass only; otherwise returns once the next is due: the interval is up or, while the
    /// Photos library is a source, the library changed. A wait that is cancelled is `cancelled`.
    package func another() async throws(PoolError) -> Bool {
        guard timer != nil else { return false }
        var due = wakeups.makeAsyncIterator()
        guard await due.next() != nil, !Task.isCancelled else { throw .cancelled }
        return true
    }

    /// `sources` are the ones this pass reads, so the Photos library is among them only with access granted: nothing
    /// but `pool permissions request` may bring up the Photos prompt.
    private func observe(_ sources: [any AssetSource]) {
        guard timer != nil else { return }
        let observes = sources.contains { $0.id == PhotoLibrarySource.sourceID }
        let dropped = libraryChanges.withLock { [wake] forwarding -> Task<Void, Never>? in
            guard observes else {
                defer { forwarding = nil }
                return forwarding
            }
            if forwarding == nil {
                // Settled first, since iCloud delivers changes in bursts.
                let changes = PhotoLibrarySource.changes().debounce(for: .seconds(5))
                forwarding = Task { for await _ in changes { wake.yield() } }
            }
            return nil
        }
        // Outside the lock: a cancel runs the stream's end, which unregisters the observer with Photos.
        dropped?.cancel()
    }
}
