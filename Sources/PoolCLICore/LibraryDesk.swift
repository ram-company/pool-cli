import Foundation
import Synchronization
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolKit

/// Every change `pool` makes to a library, as `PeopleDesk` is for people: what a command would do,
/// the change itself through the photos' own source, the index rows it touched, and the commands
/// that take it back.
public struct LibraryDesk: Sendable {
    public enum Action: Sendable, Hashable {
        case delete, favorite, unfavorite, hide
        case createAlbum(title: String)
        /// Albums are named by title or id, as `--album` takes them.
        case renameAlbum(String, title: String)
        case deleteAlbum(String)
        case addToAlbum(String)
        case removeFromAlbum(String)
        case moveBetweenAlbums(from: String, to: String)

        /// Whether the change is the person's to agree to first, because pool cannot take it back:
        /// deleted photos come back only in Photos, an album it makes again is a new one, and Photos
        /// stops showing pool a photo once it is hidden. The system asks them once more.
        public var needsAgreement: Bool {
            switch self {
            case .delete, .deleteAlbum, .hide: true
            default: false
            }
        }

        /// Whether photos the index does not hold may be named: what makes a deleted album again
        /// names every photo it held, and some may have left the index since.
        var takesUnindexed: Bool {
            switch self {
            case .createAlbum: true
            default: false
            }
        }
    }

    public struct Report: Sendable, Hashable, Encodable {
        /// The kind of change: `delete`, `album.add`.
        public var change: String
        /// False for a preview: nothing was changed.
        public var applied: Bool
        /// How many photos the command named.
        public var photos: Int
        /// Of them, how many the change took effect on, and how many were already so; nil in a preview.
        public var changed: Int?
        public var unchanged: Int?
        /// The ones the library no longer has, and the ones it only shows and will not change.
        public var missing: [String]
        public var refused: [String]
        public var album: ChangeOutcome.Album?
        /// The commands that take the change back, in order; empty when only the person can, in Photos.
        public var undo: [String]
        public var message: String

        func noting(_ sentence: String) -> Report {
            var report = self
            report.message += " " + sentence
            return report
        }
    }

    /// What a command comes to before anything changes: one source, its change, and the albums the
    /// change names as the index holds them, in the order the command gave them.
    struct Plan: Sendable, Hashable {
        var source: String
        var change: LibraryChange
        var albums: [PhotoStore.AlbumSummary] = []
        /// The albums the command named by title: the index's word for which album that is may be old.
        var byTitle: [PhotoStore.AlbumSummary] = []
    }

    let store: PhotoStore
    /// How long a change waits when the system asks the person about it; nil waits for good.
    let patience: Duration?
    /// Where every change that was applied, declined or left unanswered is written down.
    let log: ChangeLog
    /// Opens a source by the id stored with its photos.
    let open: @Sendable (String) throws(PoolError) -> any AssetSource

    @_spi(PoolCLI) public init(store: PhotoStore, patience: Duration?, log: ChangeLog = ChangeLog(), open: @escaping @Sendable (String) throws(PoolError) -> any AssetSource) {
        self.store = store
        self.patience = patience
        self.log = log
        self.open = open
    }

    /// Makes the change, or with `preview` only says what it would do. Everything that can be
    /// refused from the index and the source's own word is refused before anything changes.
    /// After `change.unanswered` the change may still be made once the person answers: see `answered`.
    /// So a change the system asks about is refused while an earlier one is unanswered, unless `askAgain`.
    public func run(_ action: Action, photos ids: [String], preview: Bool, askAgain: Bool = false) async throws(PoolError) -> Report {
        let plan = try plan(for: action, photos: ids)
        let source = try open(plan.source)
        let change = plan.change
        guard source.changeKinds.contains(change.kind) else {
            throw .change(.unsupported(source: plan.source, kind: change.kind.rawValue))
        }
        try await requireCurrent(plan.byTitle, in: source)
        // A cancel that arrived while the source was asked must not let the change start.
        guard !Task.isCancelled else { throw .cancelled }
        guard !preview else {
            return Report(
                change: change.kind.rawValue, applied: false, photos: change.photos.count, missing: [], refused: [], album: nil, undo: [],
                message: try previewSentence(action, plan))
        }
        if action.needsAgreement, !askAgain, let waiting = try unanswered(in: plan.source) {
            throw .change(.pending(kind: waiting.change, since: waiting.date))
        }
        var entry = ChangeLog.Entry(
            id: UUID().uuidString, date: Date(), source: plan.source, change: change.kind.rawValue, state: .applied, asked: action.needsAgreement, photos: change.photos.count,
            changed: nil, album: plan.albums.last.map { .init(id: $0.id, title: $0.title) }, undo: [], message: "", waiting: nil)
        let waiting = ChangeLog.Waiting(photos: change.photos, album: plan.albums.first?.id)
        if action.needsAgreement {
            // Written before the system is asked: its question outlives this command's wait, a cancel and a kill,
            // and a command in another terminal must find it. A log that cannot take the line stops the change.
            (entry.state, entry.waiting, entry.message) = (.unanswered, waiting, "macOS was asked; no answer is recorded.")
            // An album that goes on a later yes leaves no outcome to build its way back from, so the index's word is kept.
            if case .deleteAlbum = change, let album = plan.albums.first {
                entry.undo = [Self.command(for: .createAlbum(title: album.title, photos: try fromIndex { () throws(IndexError) in try store.photoIDs(inAlbum: album.id, source: plan.source) }))].compactMap(\.self)
            }
            try log.append(entry)
        }
        // The system asks the person before a hide or a delete; any change waits no longer than this.
        let outcome: ChangeOutcome
        let handoff = Handoff()
        do throws(PoolError) {
            outcome = try await Self.answered(within: patience) { () throws(PoolError) in
                guard handoff.take() else { throw .cancelled }
                do throws(ChangeFailure) {
                    return try await source.apply(change)
                } catch {
                    throw PoolError(error, source: plan.source)
                }
            }
        } catch {
            // A refusal and a question left open are written down; the question is what the next command checks for.
            switch error {
            case .change(.unanswered): (entry.state, entry.waiting) = (.unanswered, waiting)
            case .change(.declined): (entry.state, entry.waiting, entry.undo) = (.declined, nil, [])
            // The question a cancelled command asked is still on the screen: its line stays unanswered.
            // A cancel that withdrew the change before the source was handed it asked nothing.
            case .cancelled:
                guard handoff.withdraw(), action.needsAgreement else { throw error }
                (entry.state, entry.waiting, entry.undo) = (.failed, nil, [])
            default:
                guard action.needsAgreement else { throw error }
                (entry.state, entry.waiting, entry.undo) = (.failed, nil, [])
            }
            entry.message = error.message
            try? log.append(entry)
            throw error
        }
        var message = Self.sentence(action, outcome)
        do throws(PoolError) {
            try fromIndex { () throws(IndexError) in try store.project(change, outcome, source: plan.source) }
        } catch {
            // The library changed; only pool's copy of it is behind.
            message += " The index could not be brought in line (\(error.message)); `pool index` does it."
        }
        let report = Report(
            change: change.kind.rawValue, applied: true, photos: change.photos.count,
            changed: outcome.changed.count, unchanged: outcome.unchanged.count, missing: outcome.missing, refused: outcome.refused,
            album: outcome.album, undo: outcome.inverse.compactMap(Self.command), message: message)
        (entry.state, entry.waiting) = (.applied, nil)
        (entry.changed, entry.album, entry.undo, entry.message) = (report.changed, report.album, report.undo, report.message)
        do throws(PoolError) {
            try log.append(entry)
        } catch {
            return report.noting("The change was made but could not be written to the log (\(error.message)).")
        }
        return report
    }

    /// The latest change of `source` that the system asked about, when no answer is recorded and the
    /// index does not show that it went through after all: its album is still indexed, or any photo
    /// it named is. It errs towards holding: a photo may leave the index for another reason while the
    /// question is up, and one the library only shows stays after a yes, which `--ask-again` is for.
    private func unanswered(in source: String) throws(PoolError) -> ChangeLog.Entry? {
        guard let last = try log.latestAsked(in: source), last.state == .unanswered, let waiting = last.waiting else { return nil }
        if let album = waiting.album {
            return try fromIndex { () throws(IndexError) in try store.albums() }.contains { $0.source == source && $0.id == album } ? last : nil
        }
        return try fromIndex { () throws(IndexError) in try store.records(ids: waiting.photos) }.isEmpty ? nil : last
    }

    /// A title is settled against the index, which may be older than the library: an album renamed
    /// in Photos since, or a title another album took, would make the change land on the wrong one.
    /// So an album named by title must still be the only one of that title in the source itself.
    private func requireCurrent(_ albums: [PhotoStore.AlbumSummary], in source: any AssetSource) async throws(PoolError) {
        guard !albums.isEmpty else { return }
        let live: [ChangeOutcome.Album]
        do throws(SourceError) {
            live = try await source.changeableAlbums()
        } catch {
            throw PoolError(error)
        }
        for album in albums {
            let titled = live.filter { $0.title.nameKey == album.title.nameKey }
            guard titled.map(\.id) == [album.id] else {
                throw .change(.refused("The album the index calls \"\(album.title)\" is not the one album of that title in the library any more. Run `pool index` and look at `pool albums`, or name the album by its id."))
            }
        }
    }

    // MARK: - What a command means

    func plan(for action: Action, photos ids: [String]) throws(PoolError) -> Plan {
        var seen = Set<String>()
        let ids = ids.filter { seen.insert($0).inserted }
        let source = try source(of: ids, unindexed: action.takesUnindexed)
        var byTitle = [PhotoStore.AlbumSummary]()
        func photos() throws(PoolError) -> String {
            guard let source else {
                throw .query(.invalidArgument("Name the photos by id; `pool search` with --format ids lists the ones a search or a filter finds."))
            }
            return source
        }
        func titled(_ title: String) throws(PoolError) -> String {
            let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { throw .query(.invalidArgument("An album needs a title.")) }
            return title
        }
        func album(_ name: String, holding source: String?) throws(PoolError) -> PhotoStore.AlbumSummary {
            let album = try fromIndex { () throws(IndexError) in try store.album(named: name) }
            guard album.kind == .album else {
                throw .change(.refused("\"\(album.title)\" is a \(album.kind.rawValue) album: only an album of the person's own can be changed, kind `album` in `pool albums`."))
            }
            guard source == nil || source == album.source else {
                throw .change(.refused("\"\(album.title)\" holds photos of \(album.source) only."))
            }
            if album.id != name { byTitle.append(album) }
            return album
        }
        switch action {
        case .delete: return Plan(source: try photos(), change: .delete(photos: ids))
        case .favorite: return Plan(source: try photos(), change: .favorite(photos: ids, isFavorite: true))
        case .unfavorite: return Plan(source: try photos(), change: .favorite(photos: ids, isFavorite: false))
        case .hide: return Plan(source: try photos(), change: .hide(photos: ids, isHidden: true))
        case .createAlbum(let title):
            return Plan(source: source ?? PhotoLibrarySource.sourceID, change: .createAlbum(title: try titled(title), photos: ids))
        case .renameAlbum(let name, let title):
            let album = try album(name, holding: nil)
            return Plan(source: album.source, change: .renameAlbum(album: album.id, title: try titled(title)), albums: [album], byTitle: byTitle)
        case .deleteAlbum(let name):
            let album = try album(name, holding: nil)
            return Plan(source: album.source, change: .deleteAlbum(album: album.id), albums: [album], byTitle: byTitle)
        case .addToAlbum(let name):
            let album = try album(name, holding: try photos())
            return Plan(source: album.source, change: .addToAlbum(album: album.id, photos: ids), albums: [album], byTitle: byTitle)
        case .removeFromAlbum(let name):
            let album = try album(name, holding: try photos())
            return Plan(source: album.source, change: .removeFromAlbum(album: album.id, photos: ids), albums: [album], byTitle: byTitle)
        case .moveBetweenAlbums(let from, let to):
            let leaving = try album(from, holding: try photos()), entering = try album(to, holding: leaving.source)
            guard leaving.id != entering.id else { throw .query(.invalidArgument("A move needs two different albums.")) }
            return Plan(source: leaving.source, change: .moveBetweenAlbums(from: leaving.id, to: entering.id, photos: ids), albums: [leaving, entering], byTitle: byTitle)
        }
    }

    /// The one source that holds `ids`, nil for none. An id the index does not hold is refused,
    /// unless `unindexed` sends it to the Photos library, which says for itself what it no longer has.
    private func source(of ids: [String], unindexed: Bool) throws(PoolError) -> String? {
        let records = try fromIndex { () throws(IndexError) in try store.records(ids: ids) }
        let unknown = Set(ids).subtracting(records.map(\.id))
        guard unknown.isEmpty || unindexed else { throw .notFound(unknown.sorted()) }
        var sources = Set(records.map(\.source))
        if !unknown.isEmpty { sources.insert(PhotoLibrarySource.sourceID) }
        guard sources.count <= 1 else {
            throw .change(.refused("These photos come from \(sources.count) sources; change one source's photos at a time."))
        }
        return sources.first
    }

    // MARK: - Words

    private static func counted(_ count: Int) -> String { count == 1 ? "1 photo" : "\(count) photos" }

    private func previewSentence(_ action: Action, _ plan: Plan) throws(PoolError) -> String {
        let ids = plan.change.photos, photos = Self.counted(ids.count), unchanged = "Nothing was changed."
        let agreement = "is the person's decision: add --yes only after their yes. macOS then asks them once more at the Mac."
        func title(_ index: Int) -> String { plan.albums.indices.contains(index) ? plan.albums[index].title : "" }
        switch action {
        case .delete:
            let favorites = try fromIndex { () throws(IndexError) in try store.records(ids: ids) }.count(where: \.isFavorite)
            let noted = favorites > 0 ? " (\(favorites) of them favourites)" : ""
            return "Would delete \(photos)\(noted). \(unchanged) Deleting \(agreement) The photos go to Photos' Recently Deleted."
        case .deleteAlbum:
            let count = plan.albums.first?.count ?? 0
            return "Would delete the album \"\(title(0))\"; its \(Self.counted(count)) \(count == 1 ? "stays" : "stay") in the library. \(unchanged) Deleting it \(agreement)"
        case .favorite: return "Would mark \(photos) as \(ids.count == 1 ? "a favourite" : "favourites"). \(unchanged)"
        case .unfavorite: return "Would take \(photos) out of the favourites. \(unchanged)"
        case .hide:
            return "Would hide \(photos). \(unchanged) pool cannot show a hidden photo again: only the person can, in Photos' Hidden album. So hiding \(agreement)"
        case .createAlbum(let title): return "Would make the album \"\(title.trimmingCharacters(in: .whitespacesAndNewlines))\" with \(photos). \(unchanged)"
        case .renameAlbum(_, let new): return "Would rename the album \"\(title(0))\" to \"\(new.trimmingCharacters(in: .whitespacesAndNewlines))\". \(unchanged)"
        case .addToAlbum: return "Would add \(photos) to \"\(title(0))\". \(unchanged)"
        case .removeFromAlbum: return "Would take \(photos) out of \"\(title(0))\"; they stay in the library. \(unchanged)"
        case .moveBetweenAlbums: return "Would move \(photos) from \"\(title(0))\" into \"\(title(1))\". \(unchanged)"
        }
    }

    static func sentence(_ action: Action, _ outcome: ChangeOutcome) -> String {
        var parts = [String]()
        switch action {
        case .delete, .favorite, .unfavorite, .hide, .addToAlbum, .removeFromAlbum, .moveBetweenAlbums:
            parts.append(outcome.changed.isEmpty ? "Nothing was changed." : done(action, outcome))
        case .createAlbum, .renameAlbum, .deleteAlbum:
            parts.append(done(action, outcome))
        }
        if !outcome.unchanged.isEmpty { parts.append("\(counted(outcome.unchanged.count)) needed no change.") }
        if !outcome.missing.isEmpty { parts.append("\(counted(outcome.missing.count)) \(outcome.missing.count == 1 ? "is" : "are") no longer in the library.") }
        if !outcome.refused.isEmpty { parts.append("\(counted(outcome.refused.count)) could not be changed: the library only shows \(outcome.refused.count == 1 ? "it" : "them").") }
        return parts.joined(separator: " ")
    }

    private static func done(_ action: Action, _ outcome: ChangeOutcome) -> String {
        let count = outcome.changed.count, photos = counted(count), one = count == 1, title = outcome.album?.title ?? ""
        switch action {
        case .delete:
            return "Deleted \(photos): \(one ? "it is" : "they are") in Photos' Recently Deleted, where the person can recover \(one ? "it" : "them") for about 30 days."
        case .favorite: return "Marked \(photos) as \(one ? "a favourite" : "favourites")."
        case .unfavorite: return "\(photos) \(one ? "is" : "are") no longer \(one ? "a favourite" : "favourites")."
        case .hide: return "Hid \(photos): \(one ? "it is" : "they are") in Photos' Hidden album and out of pool's index. Only the person can show \(one ? "it" : "them") again, in Photos."
        case .createAlbum: return count == 0 ? "Made the empty album \"\(title)\"." : "Made the album \"\(title)\" with \(photos)."
        case .renameAlbum: return outcome.inverse.isEmpty ? "The album is already called \"\(title)\"." : "Renamed the album to \"\(title)\"."
        case .deleteAlbum: return "Deleted the album \"\(title)\". Its photos stay in the library."
        case .addToAlbum: return "Added \(photos) to \"\(title)\"."
        case .removeFromAlbum: return "Took \(photos) out of \"\(title)\"; \(one ? "it stays" : "they stay") in the library."
        case .moveBetweenAlbums: return "Moved \(photos) into \"\(title)\"."
        }
    }

    /// The command that makes `change`: how a result says how to take itself back. It never carries
    /// an agreement, so one that deletes an album previews like any other delete.
    static func command(for change: LibraryChange) -> String? {
        func line(_ command: [String], _ arguments: [String]) -> String {
            // A title or an id that starts with a dash must not be read as an option.
            let terminator = arguments.contains { $0.hasPrefix("-") } ? ["--"] : []
            return (["pool"] + command + terminator + arguments.map(Argv.quoted)).joined(separator: " ")
        }
        return switch change {
        case .delete: nil
        case .favorite(let photos, let isFavorite): line([isFavorite ? "favorite" : "unfavorite"], photos)
        // Photos stops showing pool a hidden photo, so no command of pool's takes a hide back.
        case .hide: nil
        case .createAlbum(let title, let photos): line(["albums", "create"], [title] + photos)
        case .renameAlbum(let album, let title): line(["albums", "rename"], [album, title])
        case .deleteAlbum(let album): line(["albums", "delete"], [album])
        case .addToAlbum(let album, let photos): line(["albums", "add"], [album] + photos)
        case .removeFromAlbum(let album, let photos): line(["albums", "remove"], [album] + photos)
        case .moveBetweenAlbums(let from, let to, let photos): line(["albums", "move"], [from, to] + photos)
        }
    }

    // MARK: - Waiting on the person

    /// Whether a change goes to its source, decided once by whoever gets there first: the worker
    /// taking it, or a cancel withdrawing it. The worker outlives a cancelled wait, so without this
    /// it could ask the system after the command had recorded that nothing was asked.
    final class Handoff: Sendable {
        private let taken = Mutex<Bool?>(nil)

        /// True when the change may go to the source; false when a cancel withdrew it first.
        func take() -> Bool {
            taken.withLock { taken in
                if taken == nil { taken = true }
                return taken == true
            }
        }

        /// True when the change was withdrawn before the worker took it.
        func withdraw() -> Bool {
            taken.withLock { taken in
                if taken == nil { taken = false }
                return taken == false
            }
        }
    }

    /// Runs `work`, giving up after `patience` or when the caller is cancelled. The system's question
    /// to the person has no cancel and outlives the process that caused it: it stays on the screen,
    /// and a later yes still makes the change. Giving up only stops the caller from waiting.
    static func answered<Value: Sendable>(
        within patience: Duration?, _ work: @escaping @Sendable () async throws(PoolError) -> Value,
    ) async throws(PoolError) -> Value {
        guard let patience else { return try await work() }
        guard !Task.isCancelled else { throw .cancelled }
        typealias Waiting = CheckedContinuation<Result<Value, PoolError>, Never>
        let state = Mutex<(waiting: Waiting?, ended: Result<Value, PoolError>?)>((nil, nil))
        // The first ending wins; one that comes before the continuation is in place is kept for it.
        let finish: @Sendable (Result<Value, PoolError>) -> Void = { result in
            let waiting: Waiting? = state.withLock { state in
                guard state.ended == nil else { return nil }
                state.ended = result
                defer { state.waiting = nil }
                return state.waiting
            }
            waiting?.resume(returning: result)
        }
        let timer = Task {
            guard (try? await Task.sleep(for: patience)) != nil else { return }
            finish(.failure(.change(.unanswered(seconds: Int(patience.components.seconds)))))
        }
        defer { timer.cancel() }
        Task {
            do throws(PoolError) {
                finish(.success(try await work()))
            } catch {
                finish(.failure(error))
            }
        }
        let result: Result<Value, PoolError> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let ended = state.withLock { state in
                    if state.ended == nil { state.waiting = continuation }
                    return state.ended
                }
                if let ended { continuation.resume(returning: ended) }
            }
        } onCancel: {
            finish(.failure(.cancelled))
        }
        return try result.get()
    }
}
