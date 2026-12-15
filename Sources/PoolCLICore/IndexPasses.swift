import AsyncAlgorithms
package import Foundation
import Synchronization
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolKit

/// The passes of one `pool index`: one, or with an interval one per wake-up until it is stopped. Each runs under the
/// index lock over the sources the index names once the lock is held, never over a list read earlier: `pool sources
/// remove` takes the same lock, so a source removed between two passes is gone from the next and one added is there.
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
        libraryChanges.withLock { $0?.cancel() }
    }

    /// Runs one pass with the lock held, which ends with `pass`. `waiting` waits out another indexer's pass
    /// instead of failing with `indexing.busy`.
    package func run<Report>(
        waiting: Bool, onWait: (Int32) -> Void = { _ in }, _ pass: (_ sources: [any AssetSource]) async throws(PoolError) -> Report,
    ) async throws(PoolError) -> Report {
        let lock = try await fromIndex { () async throws(IndexError) in try await IndexLock.acquire(for: index, waiting: waiting, onWait: onWait) }
        defer { lock.release() }
        let photoLibrary = photoLibrary
        let sources = try fromIndex { () throws(IndexError) in try store.sources() }.map { id throws(PoolError) -> any AssetSource in
            do throws(SourceError) { return try AssetSources.source(id: id, photoLibrary: photoLibrary) } catch { throw PoolError(error) }
        }
        observe(sources)
        return try await pass(sources)
    }

    /// False when there is one pass only; otherwise returns once the next is due: the interval is up or, while the
    /// Photos library is a source, the library changed. A wait that is cancelled is `cancelled`.
    package func another() async throws(PoolError) -> Bool {
        guard timer != nil else { return false }
        var due = wakeups.makeAsyncIterator()
        guard await due.next() != nil, !Task.isCancelled else { throw .cancelled }
        return true
    }

    /// Only with access already granted: nothing but `pool permissions request` may bring up the Photos prompt.
    private func observe(_ sources: [any AssetSource]) {
        guard timer != nil else { return }
        let observes = sources.contains { $0.id == PhotoLibrarySource.sourceID } && PhotoLibrarySource.access == .authorized
        libraryChanges.withLock { [wake] forwarding in
            if !observes {
                forwarding?.cancel()
                forwarding = nil
            } else if forwarding == nil {
                // Settled first, since iCloud delivers changes in bursts.
                let changes = PhotoLibrarySource.changes().debounce(for: .seconds(5))
                forwarding = Task { for await _ in changes { wake.yield() } }
            }
        }
    }
}
