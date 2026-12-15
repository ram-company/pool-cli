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
    /// Whether the library changed since the last wait, or who waits for it to.
    private let wake = Mutex(Wake.quiet)
    /// Nil without an interval: there is one pass and nothing to wake. The interval counts from the end of a
    /// pass, so a pass longer than it, or a Mac asleep through several, is followed by one wait, not by a pass per tick.
    private let interval: Duration?
    /// Forwards the Photos library's changes while it is a source of the last pass; nil while it is not.
    private let libraryChanges = Mutex<Task<Void, Never>?>(nil)

    /// `photoLibrary` is the source returned for the Photos library's id, with the host's extras.
    package init(store: PhotoStore, index: URL = PhotoStore.defaultURL, photoLibrary: (any AssetSource)?, every interval: Duration? = nil) {
        self.store = store
        self.index = index
        self.photoLibrary = photoLibrary
        self.interval = interval
    }

    deinit {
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
                guard interval != nil else { throw error }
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
        guard let interval else { return false }
        await withTaskGroup { group in
            group.addTask { try? await Task.sleep(for: interval, clock: .continuous) }
            group.addTask { await self.libraryChange() }
            await group.next()
            group.cancelAll()
        }
        guard !Task.isCancelled else { throw .cancelled }
        return true
    }

    /// `sources` are the ones this pass reads, so the Photos library is among them only with access granted: nothing
    /// but `pool permissions request` may bring up the Photos prompt.
    private func observe(_ sources: [any AssetSource]) {
        guard interval != nil else { return }
        let observes = sources.contains { $0.id == PhotoLibrarySource.sourceID }
        let dropped = libraryChanges.withLock { forwarding -> Task<Void, Never>? in
            guard observes else {
                defer { forwarding = nil }
                return forwarding
            }
            if forwarding == nil {
                // Settled first, since iCloud delivers changes in bursts.
                let changes = PhotoLibrarySource.changes().debounce(for: .seconds(5))
                forwarding = Task { [weak self] in
                    for await _ in changes { self?.send(.changed) }
                }
            }
            return nil
        }
        // Outside the lock: a cancel runs the stream's end, which unregisters the observer with Photos.
        dropped?.cancel()
    }

    /// Returns once the library changes, at once when it changed during the pass; a cancelled wait returns too.
    private func libraryChange() async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                send(.waiting(id, waiter))
            }
        } onCancel: {
            send(.cancelled(id))
        }
    }

    private func send(_ event: Wake.Event) {
        wake.withLock { $0.handle(event) }?.resume()
    }
}

/// Between two passes of a watcher: a change of the library is kept until a wait takes it, and a wait is
/// resumed exactly once, by a change or by its own cancellation.
enum Wake {
    case quiet
    case changed
    case waiting(UUID, CheckedContinuation<Void, Never>)
    /// A wait cancelled before it was stored.
    case cancelledEarly(UUID)

    enum Event {
        case changed
        case waiting(UUID, CheckedContinuation<Void, Never>)
        case cancelled(UUID)
    }

    /// The new state, and the wait to resume.
    mutating func handle(_ event: Event) -> CheckedContinuation<Void, Never>? {
        switch (self, event) {
        case (.quiet, .changed), (.changed, .changed), (.cancelledEarly, .changed):
            self = .changed
            return nil
        case (.waiting(_, let waiter), .changed):
            self = .quiet
            return waiter
        case (.changed, .waiting(_, let waiter)):
            self = .quiet
            return waiter
        case (.cancelledEarly(let cancelled), .waiting(let id, let waiter)) where id == cancelled:
            self = .quiet
            return waiter
        case (.quiet, .waiting(let id, let waiter)), (.cancelledEarly, .waiting(let id, let waiter)):
            // A cancellation left behind by an earlier wait, which a change had already resumed, is no longer anyone's.
            self = .waiting(id, waiter)
            return nil
        case (.waiting(let id, let waiter), .cancelled(let cancelled)) where id == cancelled:
            self = .quiet
            return waiter
        case (.quiet, .cancelled(let id)), (.cancelledEarly, .cancelled(let id)):
            self = .cancelledEarly(id)
            return nil
        case (.changed, .cancelled), (.waiting, .cancelled):
            // A change resumed it already, and stays for the next wait.
            return nil
        case (.waiting, .waiting(_, let waiter)):
            // One watcher waits at a time; a second would never be resumed.
            assertionFailure("two waits for one library change")
            return waiter
        }
    }
}
