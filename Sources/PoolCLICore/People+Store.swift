import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolFaceGrouping
@_spi(PoolCLI) import PoolKit

/// PoolKit's `People` on pool's index, with pool's face models and its errors.
extension People {
    /// What the index and its people store say now.
    @_spi(PoolCLI) public static func current(store: PhotoStore) throws(PoolError) -> People {
        let record: PeopleRecord
        do throws(PeopleError) { record = try store.people.load() } catch { throw PoolError(error) }
        return try current(store: store, record: record)
    }

    @_spi(PoolCLI) public static func current(store: PhotoStore, record: PeopleRecord) throws(PoolError) -> People {
        let sources = try FaceEmbedders.sources()
        return try fromIndex { () throws(IndexError) in try current(index: store, record: record, sources: sources) }
    }

    /// Groups the index's faces again with `FaceGrouping`. Without `options` the settings are the ones
    /// measured for the model whose vectors are grouped.
    @discardableResult
    @_spi(PoolCLI) public static func regroup(
        store: PhotoStore, record: PeopleRecord, source preferred: String? = nil, revision: String? = nil,
        options: FaceGrouping.Options? = nil, gate: FaceGate = FaceGate(),
    ) throws(PoolError) -> GroupingSummary {
        try regroup(store: store, record: record, source: preferred, revision: revision, counting: gate) { source, _ in
            PoolFaceGrouper(options: options ?? .tuned(for: source), gate: gate)
        }
    }

    /// The same with any grouper, made for the model and revision whose vectors are grouped; nil keeps the stored
    /// groups. A maker's own error comes out as it is.
    @discardableResult
    @_spi(PoolCLI) public static func regroup(
        store: PhotoStore, record: PeopleRecord, source preferred: String? = nil, revision: String? = nil, counting gate: FaceGate = FaceGate(),
        grouper makeGrouper: (_ source: String, _ revision: String) throws(PoolError) -> (any FaceGrouper)?,
    ) throws(PoolError) -> GroupingSummary {
        let sources = try FaceEmbedders.sources()
        var makerFailure: PoolError?
        var made = [any FaceGrouper]()
        do throws(GroupingError<IndexError>) {
            return try regroup(index: store, record: record, sources: sources, source: preferred, revision: revision, counting: gate) {
                source, revision throws(FaceModelError) -> (any FaceGrouper)? in
                do throws(PoolError) {
                    let grouper = try makeGrouper(source, revision)
                    if let grouper { made.append(grouper) }
                    return grouper
                } catch {
                    makerFailure = error
                    throw .unreadable(error.message)
                }
            }
        } catch {
            switch error {
            case .index(let error): throw PoolError(error)
            // A connector's program that failed while grouping says why in its own error.
            case .grouper(let error): throw makerFailure ?? made.lazy.compactMap { ($0 as? ConnectorGrouper)?.session.failure }.first ?? PoolError(error)
            @unknown default: throw PoolError.io("\(error)")
            }
        }
    }

    @_spi(PoolCLI) public func likenesses(store: PhotoStore, record: PeopleRecord, atLeast: Float? = nil) throws(PoolError) -> [Int: Likeness] {
        let sources = try FaceEmbedders.sources()
        return try fromIndex { () throws(IndexError) in try likenesses(index: store, record: record, sources: sources, atLeast: atLeast) }
    }
}

/// The people a query names, as the people code works them out now: what search, listings and
/// index scopes resolve `--person` through.
@_spi(PoolCLI) public struct CurrentPeople: PeopleLookup {
    let store: PhotoStore

    public init(store: PhotoStore) {
        self.store = store
    }

    public func people(named names: [String]) throws(PoolError) -> [PersonPhotos] {
        let people = try People.current(store: store)
        return try names.map { name throws(PoolError) in
            guard let person = people.person(matching: name) else {
                throw .query(.unknownName(.person, name, known: PhotoStore.close(name, among: people.people.map { $0.isOwner ? "me" : $0.name })))
            }
            return person.photos
        }
    }
}

extension PhotoStore {
    /// The query ready to run, with the people it names resolved.
    public func resolved(_ query: PhotoQuery) throws(PoolError) -> PhotoQuery {
        try CurrentPeople(store: self).resolving(fromIndex { () throws(IndexError) in try settled(query) })
    }

    /// What else the index holds about each photo, for `pool show`, with who is in it.
    public func membership(ids: [String]) throws(PoolError) -> [String: Membership] {
        let people = ids.isEmpty ? [] : try People.current(store: self).people.map(\.photos)
        return try fromIndex { () throws(IndexError) in try membership(ids: ids, people: people) }
    }

    /// The source and revision the groups are made from, among pool's face models.
    func groupingSource(preferring preferred: (source: String, revision: String)? = nil) throws(PoolError) -> (source: String, revision: String)? {
        let sources = try FaceEmbedders.sources()
        return try fromIndex { () throws(IndexError) in try groupingSource(known: sources, preferring: preferred) }
    }

    /// The vectors of `source` at `revision` for the faces `keep` lets in, as rows for grouping.
    func faceVectors(source: String, revision: String, keep: (Int64) -> Bool = { _ in true }) throws(PoolError) -> FaceGrouping.Faces {
        let rows = try fromIndex { () throws(IndexError) in try faceVectorRows(source: source, revision: revision, keep: keep) }
        return FaceGrouping.Faces(ids: rows.ids, dimension: rows.dimension, values: rows.values)
    }
}
