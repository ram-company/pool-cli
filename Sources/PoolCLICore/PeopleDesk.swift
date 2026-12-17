internal import Accelerate
public import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolKit
@_spi(PoolCLI) import PoolFaceGrouping

/// Everything a person or an agent can do about people, in one place: the `pool people` commands
/// call these and add nothing of their own, and so must any other surface. Each change is one
/// decision in the people store; the index is only read.
public struct PeopleDesk: Sendable {
    @_spi(PoolCLI) public let store: PhotoStore
    private var people: Records { Records(store: store.people) }

    @_spi(PoolCLI) public init(store: PhotoStore) {
        self.store = store
    }

    @_spi(PoolCLI) public typealias Target = PeopleTarget

    /// The two commands most answers about people point at.
    public static let findFaces = Next("pool index --people", why: "Finds the faces in your photos and groups them; takes minutes, so ask the person first.")
    public static let unnamedGroups = Next("pool people groups --unnamed", why: "The groups of faces nobody has named, largest first.")

    /// What a change did, in a sentence, with the commands that usually follow.
    public struct Outcome: Sendable, Hashable, Codable {
        /// The decisions this change wrote, so a caller can take back exactly these.
        public var decisions = [Int]()
        /// The id the person the change was about goes by after it: someone only Photos named gets
        /// an id of the record's own the first time a decision is about them.
        public var person: String?
        public var message: String
        public var next: [Next]

        private enum CodingKeys: String, CodingKey {
            case message, next
        }
    }

    public func current() throws(PoolError) -> People {
        try People.current(store: store)
    }

    /// One reading of what the person said and of everyone it gives, for a surface that asks several
    /// things of one moment: the review's next card reads once, not once per question.
    public struct Reading: Sendable {
        let record: PeopleRecord
        let current: People
    }

    public func read() throws(PoolError) -> Reading {
        let record = try people.load()
        return Reading(record: record, current: try People.current(store: store, record: record))
    }

    private func read(unless given: Reading?) throws(PoolError) -> Reading {
        if let given { return given }
        return try read()
    }

    /// What a surface showed when it asked about a group: the faces in it and the revision of what
    /// the person had said so far. A change that carries it is refused with `people.changed` when
    /// either has moved since, so an answer never lands on something the person did not see.
    public struct Seen: Sendable, Hashable {
        public var group: String
        var faces: Set<FaceAnchor>
        var revision: Int
    }

    private func anchors(of group: People.GroupView, in current: People) -> Set<FaceAnchor> {
        Set(group.faces.compactMap { current.faces[$0]?.anchor })
    }

    /// A check and the save it leads to, against one reading of what the person said: `body` gets
    /// the people as they stand and the revision they were read at, and saves expecting that
    /// revision. When another writer saved in between, it all runs again on the new record, so two
    /// commands that both saw a group as unnamed cannot both name it. With `seen`, what a surface
    /// showed the person, the reading must still be that; when it is not, it is `people.changed`
    /// at once, with no second try: the answer was to something that is no longer there.
    private func change<T>(seen: Seen? = nil, _ body: (People, Int) throws(PoolError) -> T) throws(PoolError) -> T {
        var conflict = PoolError.people(.changed)
        for _ in 0..<(seen == nil ? 16 : 1) {
            let record = try people.load()
            let current = try People.current(store: store, record: record)
            if let seen {
                guard record.revision == seen.revision, case .group(let number) = Target(seen.group), let group = current.group(number),
                      anchors(of: group, in: current) == seen.faces else { throw .people(.changed) }
            }
            do throws(PoolError) {
                return try body(current, record.revision)
            } catch {
                guard case .people(.changed) = error else { throw error }
                conflict = error
            }
        }
        throw conflict
    }

    /// A group that can be named, merged or ignored: not one that current decisions say holds two people.
    private func settled(_ text: String, in current: People) throws(PoolError) -> People.GroupView {
        let group = try group(text, in: current)
        guard !group.mixed else {
            throw .query(.invalidArgument("\(text) holds faces of two people you told apart after the faces were grouped. `pool index --people` groups them again."))
        }
        return group
    }

    /// "These faces of the group are not that person", for the same save as the assignment.
    private func rejections(_ faces: [String], among allowed: Set<Int64>, in current: People) throws(PoolError) -> [FaceAnchor] {
        var anchors = [FaceAnchor]()
        for text in faces {
            guard case .face(let id) = Target(text), allowed.contains(id), let face = current.faces[id] else { throw .people(.unknownFace(text)) }
            anchors.append(face.anchor)
        }
        return anchors
    }

    private func requireFaces(_ current: People) throws(PoolError) {
        guard !current.faces.isEmpty else { throw .people(.notIndexed) }
    }

    private func group(_ text: String, in current: People) throws(PoolError) -> People.GroupView {
        guard case .group(let number) = Target(text), let group = current.group(number) else {
            throw .query(.unknownName(.group, text, known: current.groups.prefix(5).map { "g\($0.id)" }))
        }
        return group
    }

    /// A person by id, or by a name only one person has: with namesakes (two people in Photos may
    /// share a name) a name would pick whoever comes first, so it takes the id.
    private func person(_ text: String, in current: People) throws(PoolError) -> People.PersonView {
        if let byID = current.people.first(where: { $0.id == text }) { return byID }
        let key = PeopleRecord.key(text)
        let named = current.people.filter { PeopleRecord.key($0.name) == key }
        guard named.count < 2 else { throw Self.namesakes(named) }
        guard let person = named.first ?? (key == "me" ? current.people.first(where: \.isOwner) : nil) else {
            throw .query(.unknownName(.person, text, known: PhotoStore.close(text, among: current.people.map(\.name))))
        }
        return person
    }

    private static func namesakes(_ people: [People.PersonView]) -> PoolError {
        .query(.invalidArgument("\(people.count) people are called \(people[0].name). Say which by id: \(people.map(\.id).joined(separator: ", "))."))
    }

    /// The store's way of naming someone: the record's own person, or one only a source names, by the
    /// source's own id (two people in Photos may share a name).
    private func reference(_ person: People.PersonView, in current: People) -> PersonReference {
        guard let key = person.imported, let known = current.imported.first(where: { $0.key == key }) else { return .known(person.id) }
        return .imported(known)
    }

    private func nameOf(_ person: String?, in current: People) -> String? {
        person.flatMap { id in current.people.first { $0.id == id }?.name }
    }

    // MARK: Listing

    public struct PersonRow: Sendable, Hashable, Codable {
        public var id: String
        public var name: String
        /// `me` for the library's owner.
        public var kind: String
        /// `pool` for someone named here, `photos` for someone named in Photos, `both` when joined.
        public var origin: String
        public var photos: Int
        public var faces: Int
        public var groups: Int
    }

    public func list(includingHidden: Bool = false, in reading: Reading? = nil) throws(PoolError) -> [PersonRow] {
        try read(unless: reading).current.people.filter { includingHidden || !$0.hidden }.map { person in
            PersonRow(
                id: person.id, name: person.name, kind: person.isOwner ? "me" : "person", origin: person.origin.rawValue,
                photos: person.photoRows.count, faces: person.faces.count, groups: person.groups.count)
        }
    }

    public struct GroupRow: Sendable, Hashable, Encodable {
        /// `g` and the group's number: what the other commands take.
        public var id: String
        public var faces: Int
        public var photos: Int
        /// The name of who the group is, when someone said so or Photos names most of its faces.
        public var person: String?
        /// That person's id.
        public var personID: String?
        /// True when the name is Photos' and nobody confirmed it here.
        public var suggested: Bool
        public var ignored: Bool
        /// For a group without a person: the named person its faces look most like.
        public var looksLike: People.Likeness?

        enum Key: String, CodingKey { case id, faces, photos, person, suggested, ignored, looksLike }
        enum LikenessKey: String, CodingKey { case person, similarity }

        /// A person is `{id, name}` here as in every document.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: Key.self)
            try container.encode(id, forKey: .id)
            try container.encode(faces, forKey: .faces)
            try container.encode(photos, forKey: .photos)
            if let person, let personID { try container.encode(PersonRef(id: personID, name: person), forKey: .person) }
            try container.encode(suggested, forKey: .suggested)
            try container.encode(ignored, forKey: .ignored)
            if let looksLike {
                var likeness = container.nestedContainer(keyedBy: LikenessKey.self, forKey: .looksLike)
                try likeness.encode(PersonRef(id: looksLike.person, name: looksLike.name), forKey: .person)
                try likeness.encode(looksLike.similarity, forKey: .similarity)
            }
        }
    }

    /// Groups of faces, largest first. `unnamed` leaves out groups that have a person or are ignored.
    public func groups(unnamed: Bool = false, minimumFaces: Int = 1) throws(PoolError) -> [GroupRow] {
        try groupListing(unnamed: unnamed, minimumFaces: minimumFaces).groups
    }

    /// The groups `groups` lists, and `all`: every group before `unnamed` and `minimumFaces`, which is
    /// what `pool status` counts as `faces.groups`.
    public func groupListing(unnamed: Bool = false, minimumFaces: Int = 1) throws(PoolError) -> (groups: [GroupRow], all: Int) {
        let listed = try rows(unnamed: unnamed, minimumFaces: minimumFaces)
        return (listed.rows.map(\.group), listed.all)
    }

    /// The unnamed groups as `groups` lists them, each with what a surface that shows one hands
    /// back with the answer. Rows and snapshots come from one reading of the index and the record.
    public func reviewable(minimumFaces: Int = 1, in reading: Reading? = nil) throws(PoolError) -> [(group: GroupRow, seen: Seen)] {
        try rows(unnamed: true, minimumFaces: minimumFaces, in: reading).rows
    }

    private func rows(unnamed: Bool, minimumFaces: Int, in reading: Reading? = nil) throws(PoolError) -> (rows: [(group: GroupRow, seen: Seen)], all: Int) {
        let reading = try read(unless: reading)
        let record = reading.record, current = reading.current
        try requireFaces(current)
        let likeness = try current.likenesses(store: store, record: record)
        let rows = current.groups.filter { $0.faces.count >= minimumFaces && (!unnamed || ($0.person == nil && !$0.ignored && !$0.mixed)) }.map { group in
            let row = GroupRow(
                id: "g\(group.id)", faces: group.faces.count, photos: group.photoCount, person: nameOf(group.person, in: current),
                personID: group.person, suggested: group.suggested, ignored: group.ignored, looksLike: likeness[group.id])
            return (group: row, seen: Seen(group: row.id, faces: anchors(of: group, in: current), revision: record.revision))
        }
        return (rows, current.groups.count)
    }

    // MARK: Sheets

    public struct SheetFace: Sendable, Hashable, Codable {
        /// The group or person the face was picked for, as it was asked.
        public var target: String
        /// What its cell on the sheet is labelled.
        public var label: String
        /// `f` and the face's number: what `remove-face` takes.
        public var face: String
        public var photo: String
        /// True for the one face furthest from the rest of its group, shown so a mixed group gives itself away.
        public var outlier: Bool
    }

    /// The faces a sheet of these groups and people shows, best shots first: per target up to `count`,
    /// and for a group one more, the face least like the others.
    public func sheetFaces(for targets: [String], count: Int? = nil, in reading: Reading? = nil) throws(PoolError) -> [(face: FaceRecord, row: SheetFace)] {
        let current = try read(unless: reading).current
        try requireFaces(current)
        guard !targets.isEmpty else { throw .query(.invalidArgument("Give at least one group (g12) or person.")) }
        guard targets.count <= Images.maximumSheetCount / 2 else {
            throw .query(.invalidArgument("A sheet shows \(Images.maximumSheetCount) faces, at least two of each: give at most \(Images.maximumSheetCount / 2) groups or people."))
        }
        let share = max(2, min(count ?? 12, Images.maximumSheetCount / targets.count))
        var rows = [(face: FaceRecord, row: SheetFace)]()
        for text in targets {
            let faces: [Int64], isGroup: Bool
            switch Target(text) {
            case .group: (faces, isGroup) = (try group(text, in: current).faces, true)
            case .face(let id):
                guard current.faces[id] != nil else { throw .people(.unknownFace(text)) }
                (faces, isGroup) = ([id], false)
            case .person: (faces, isGroup) = (try person(text, in: current).faces, false)
            }
            var picked = current.bestShots(of: faces, limit: isGroup ? share - 1 : share)
            let outlier = isGroup && faces.count > picked.count ? try furthest(of: faces, besides: Set(picked.map(\.id)), in: current) : nil
            if let outlier { picked.append(outlier) }
            for (position, face) in picked.enumerated() {
                let label = targets.count > 1 ? "\(text) \(position + 1)" : "\(position + 1)"
                let isOutlier = face.id == outlier?.id
                rows.append((face, SheetFace(target: text, label: label + (isOutlier ? " ?" : ""), face: "f\(face.id)", photo: face.photo, outlier: isOutlier)))
            }
        }
        return rows
    }

    /// The face least like the centre of `faces`, among those not already picked.
    private func furthest(of faces: [Int64], besides picked: Set<Int64>, in current: People) throws(PoolError) -> FaceRecord? {
        guard let source = try store.groupingSource() else { return nil }
        let wanted = Set(faces)
        let vectors = try store.faceVectors(source: source.source, revision: source.revision) { wanted.contains($0) }.canonical()
        guard vectors.ids.count > 1 else { return nil }
        let centre = FaceGrouping.centre(of: Array(vectors.ids.indices), in: vectors)
        let far = vectors.ids.indices.filter { !picked.contains(vectors.ids[$0]) }.min { vDSP.dot(vectors.row($0), centre) < vDSP.dot(vectors.row($1), centre) }
        return far.flatMap { current.faces[vectors.ids[$0]] }
    }

    /// Writes the sheet and says which face is in which cell.
    public func sheet(for targets: [String], to url: URL, count: Int? = nil, cell: Int = 240) async throws(PoolError) -> [SheetFace] {
        let rows = try sheetFaces(for: targets, count: count)
        guard !rows.isEmpty else { throw .query(.invalidArgument("There are no faces to show for \(targets.joined(separator: ", ")).")) }
        try await Images.faceSheet(rows.map { ($0.face, "\($0.row.label)  \($0.row.face)") }, store: store, to: url, cell: cell)
        return rows.map(\.row)
    }

    // MARK: Changes

    /// Says who a group is. A name someone already has is refused unless `merge`, which says the
    /// group is that person too; confirming the name Photos suggests for the group needs no flag.
    /// `removed` are faces of the group that are someone else: left out in the same save.
    public func name(_ target: String, as name: String, merge: Bool = false, without removed: [String] = [], seen: Seen? = nil) throws(PoolError) -> Outcome {
        let (group, rejected, applied) = try change(seen: seen) { current, revision throws(PoolError) in
            try requireFaces(current)
            let group = try settled(target, in: current)
            if let owner = group.person, !group.suggested, let ownerName = nameOf(owner, in: current) {
                throw .query(.invalidArgument("\(target) is already \(ownerName). `pool people rename` changes how they are called; `pool people merge \(target) --into <person>` says the group is someone else."))
            }
            let faces = current.exemplars(of: group.faces), key = PeopleRecord.key(name)
            let sameName = current.people.filter { PeopleRecord.key($0.name) == key || (key == "me" && $0.isOwner) }
            let naming: PeopleChange
            if group.suggested, let suggested = sameName.first(where: { $0.id == group.person }) {
                // Confirming the name Photos suggests means that very person, whoever else shares the name.
                naming = .assign(faces: faces, to: reference(suggested, in: current))
            } else if merge, sameName.count > 1 {
                throw Self.namesakes(sameName)
            } else if merge, let only = sameName.first {
                naming = .assign(faces: faces, to: reference(only, in: current))
            } else {
                naming = .name(faces: faces, name: name, merge: merge)
            }
            let rejected = try rejections(removed, among: Set(group.faces), in: current)
            let applied = try people.apply(expecting: revision) { record throws(PeopleError) in
                let assigned = try record.apply(naming, imported: current.imported)
                var applied = [assigned]
                // The rejections name the person the assignment made or met, whatever id that turned out to be.
                if let person = assigned.person {
                    for anchor in rejected { applied.append(try record.apply(.reject(faces: [anchor], from: .known(person.id)), imported: current.imported)) }
                }
                return applied
            }.applied
            return (group, rejected, applied)
        }
        let named = applied.first?.person?.name ?? name
        let left = rejected.isEmpty ? "" : " \(rejected.count) face\(rejected.count == 1 ? "" : "s") left out."
        return Outcome(decisions: applied.map(\.decision.id), person: applied.first?.person?.id, message: "\(target) (\(group.faces.count) faces in \(group.photoCount) photos) is \(named).\(left)", next: [
            Next("pool search --person=\(Argv.quoted(named)) --limit 20", why: "The photos \(named) is in; add text to search inside them."),
            Self.unnamedGroups,
        ])
    }

    /// Says these groups and people are `into`: a group's faces become that person's, a person
    /// becomes one with them.
    public func merge(_ targets: [String], into: String, without removed: [String] = [], seen: Seen? = nil) throws(PoolError) -> Outcome {
        guard !targets.isEmpty else { throw .query(.invalidArgument("Give at least one group (g12) or person to merge.")) }
        let (target, changes, applied) = try change(seen: seen) { current, revision throws(PoolError) in
            try requireFaces(current)
            let target = try person(into, in: current), reference = reference(target, in: current)
            var changes = [PeopleChange](), grouped = Set<Int64>()
            for text in targets {
                switch Target(text) {
                case .group:
                    let faces = try settled(text, in: current).faces
                    grouped.formUnion(faces)
                    changes.append(.assign(faces: current.exemplars(of: faces), to: reference))
                case .face(let id):
                    guard let face = current.faces[id] else { throw .people(.unknownFace(text)) }
                    changes.append(.assign(faces: [face.anchor], to: reference))
                case .person: changes.append(.merge(from: self.reference(try person(text, in: current), in: current), into: reference))
                }
            }
            // The same reference again: someone only Photos named is met by the assignment and found by the rejection.
            for anchor in try rejections(removed, among: grouped, in: current) { changes.append(.reject(faces: [anchor], from: reference)) }
            // One save for all of them: when one is refused (merging someone into themselves), none is written.
            return (target, changes, try people.apply(changes, imported: current.imported, expecting: revision).applied)
        }
        // It is saved: what follows only words the sentence, and may not turn a written change into a failure.
        let id = applied.last?.person?.id ?? target.id, name = applied.last?.person?.name ?? target.name
        let now = (try? self.current())?.people.first { $0.id == id }
        let counts = now.map { ": \($0.faces.count) faces in \($0.photoRows.count) photos now" } ?? ""
        let merged = (id: now?.id ?? id, name: now?.name ?? name)
        return Outcome(decisions: applied.map(\.decision.id), person: merged.id, message: "\(targets.joined(separator: ", ")) merged into \(merged.name)\(counts).", next: [
            // By id after `--`: a name from Photos could read like an option or a group.
            Next("pool people sheet --out \(Next.sheetFile("pool-faces.jpg")) -- \(Argv.quoted(merged.id))", why: "The best faces of \(merged.name), to check the merge."),
            Next("pool people undo", why: "Takes the last merge back\(changes.count > 1 ? "; run it \(changes.count) times for all of them" : "")."),
        ])
    }

    /// Says one face is not this person. The face stays in the index; it is only no longer theirs.
    public func removeFace(_ target: String, from name: String) throws(PoolError) -> Outcome {
        let (person, decisions) = try change { current, revision throws(PoolError) in
            guard case .face(let id) = Target(target), let face = current.faces[id] else { throw .people(.unknownFace(target)) }
            let person = try person(name, in: current)
            guard current.facePerson[id] == person.id else {
                throw .query(.invalidArgument("\(target) is not one of \(person.name)'s faces."))
            }
            let applied = try people.apply([.reject(faces: [face.anchor], from: reference(person, in: current))], imported: current.imported, expecting: revision).applied
            return (person, applied.map(\.decision.id))
        }
        return Outcome(decisions: decisions, message: "\(target) is no longer \(person.name).", next: [Next("pool people undo", why: "Takes it back.")])
    }

    /// Says this person is not in this photo, whichever face was taken for them.
    public func removePhoto(_ photo: String, from name: String) throws(PoolError) -> Outcome {
        let (person, decisions) = try change { current, revision throws(PoolError) in
            let person = try person(name, in: current)
            guard let row = try fromIndex({ () throws(IndexError) in try store.photoRows(ids: [photo]) })[photo] else { throw .notFound([photo]) }
            guard person.photoRows.contains(row) else {
                throw .query(.invalidArgument("\(person.name) is not in that photo as far as pool knows."))
            }
            let applied = try people.apply([.rejectPhoto(photo: photo, from: reference(person, in: current))], imported: current.imported, expecting: revision).applied
            return (person, applied.map(\.decision.id))
        }
        return Outcome(decisions: decisions, message: "\(person.name) is no longer in that photo.", next: [Next("pool people undo", why: "Takes it back.")])
    }

    private func subject(_ text: String, in current: People) throws(PoolError) -> (subject: SubjectReference, name: String) {
        switch Target(text) {
        case .group:
            let group = try settled(text, in: current)
            // Only a name the person gave makes the group that person. One Photos merely suggests
            // is what "different" may be about: "this group is not who Photos says".
            if let owner = group.person, !group.suggested, let person = current.people.first(where: { $0.id == owner }) {
                return (.person(reference(person, in: current)), person.name)
            }
            return (.faces(current.exemplars(of: group.faces)), text)
        case .face(let id):
            guard let face = current.faces[id] else { throw .people(.unknownFace(text)) }
            return (.faces([face.anchor]), text)
        case .person:
            let person = try person(text, in: current)
            return (.person(reference(person, in: current)), person.name)
        }
    }

    /// Says two groups or people are different: they are never merged and never suggested as one.
    public func different(_ one: String, _ other: String, seen: Seen? = nil) throws(PoolError) -> Outcome {
        let (first, second, applied) = try change(seen: seen) { current, revision throws(PoolError) in
            try requireFaces(current)
            let first = try subject(one, in: current), second = try subject(other, in: current)
            guard first.subject != second.subject else { throw .query(.invalidArgument("\(one) and \(other) are the same.")) }
            return (first, second, try people.apply([.different(first.subject, second.subject)], imported: current.imported, expecting: revision).applied)
        }
        return Outcome(decisions: applied.map(\.decision.id), message: "\(first.name) and \(second.name) are different people: they will not be merged or suggested as one.", next: [
            Next("pool people undo", why: "Takes it back."),
        ])
    }

    /// Changes what a person goes by. Their faces, photos and every decision about them stay as they are.
    public func rename(_ target: String, to name: String) throws(PoolError) -> Outcome {
        let current = try current()
        let person = try person(target, in: current)
        let applied = try people.apply(.rename(reference(person, in: current), to: name), imported: current.imported).applied
        let renamed = applied.person?.name ?? name
        return Outcome(message: "\(person.name) is \(renamed) now.", next: [
            Next("pool search --person=\(Argv.quoted(renamed)) --limit 20", why: "The photos \(renamed) is in."),
            Next("pool people undo", why: "Takes the rename back."),
        ])
    }

    /// Says a group is nobody the person cares about: it leaves the listings and is not suggested.
    public func ignore(_ target: String, seen: Seen? = nil) throws(PoolError) -> Outcome {
        let (group, applied) = try change(seen: seen) { current, revision throws(PoolError) in
            try requireFaces(current)
            let group = try settled(target, in: current)
            if let owner = group.person, !group.suggested, let name = nameOf(owner, in: current) {
                throw .query(.invalidArgument("\(target) is \(name); only a group nobody named can be ignored."))
            }
            guard !group.ignored else { throw .query(.invalidArgument("\(target) is already ignored.")) }
            return (group, try people.apply([.ignore(faces: current.exemplars(of: group.faces))], expecting: revision).applied)
        }
        return Outcome(decisions: applied.map(\.decision.id), message: "\(target) (\(group.faces.count) faces) is ignored.", next: [
            Next("pool people unignore \(target)", why: "Brings it back."), Self.unnamedGroups,
        ])
    }

    public func unignore(_ target: String) throws(PoolError) -> Outcome {
        try change { current, revision throws(PoolError) in
            let group = try group(target, in: current)
            guard let ignores = current.ignoredBy[group.id], group.ignored else { throw .query(.invalidArgument("\(target) is not ignored.")) }
            // An ignore may hold for several groups once a model split the one it was said about: it goes once.
            try people.apply(Set(ignores).sorted().map { .undo($0) }, expecting: revision)
        }
        return Outcome(message: "\(target) is back among the groups.", next: [Next("pool people sheet \(target) --out \(Next.sheetFile("pool-faces.jpg"))", why: "Its best faces, to see who it is.")])
    }

    /// Takes the latest decision that still holds back.
    public func undo() throws(PoolError) -> Outcome {
        let (record, applied) = try people.apply(.undo(nil))
        let what = applied.undone.map { Self.sentence($0, record: record, removed: applied.removed) } ?? "The last change"
        return Outcome(decisions: [applied.decision.id], message: "Took back: \(what).", next: [Next("pool people", why: "Everyone with a name, as it stands now.")])
    }

    /// Takes back exactly these decisions, in one save: a surface that undoes its own answer names
    /// what the answer wrote, since another writer's decision may be the latest by then. One that no
    /// longer holds was taken back already and is left alone.
    public func undo(decisions: [Int]) throws(PoolError) -> Outcome {
        let applied = try people.apply { record throws(PeopleError) in
            var applied = [PeopleRecord.Applied]()
            for id in decisions.reversed() where record.effective.contains(where: { $0.id == id }) { applied.append(try record.apply(.undo(id))) }
            return applied
        }.applied
        guard !applied.isEmpty else { throw .people(.nothingToUndo) }
        return Outcome(decisions: applied.map(\.decision.id), message: "Took back \(applied.count) decision\(applied.count == 1 ? "" : "s").", next: [
            Next("pool people", why: "Everyone with a name, as it stands now."),
        ])
    }

    /// A decision in words, without the faces: counts only.
    /// `removed` are the people an undo took out of the record, who still need their names here.
    static func sentence(_ decision: PeopleDecision, record: PeopleRecord, removed: [Person] = []) -> String {
        func own(_ id: String) -> String { (record.people + removed).first { $0.id == id }?.name ?? id }
        func name(_ id: String) -> String { record.person(id)?.name ?? own(id) }
        func side(_ subject: PeopleSubject) -> String {
            switch subject {
            case .person(let id): name(id)
            case .faces(let faces): "a group of faces (\(faces.count) kept as examples)"
            }
        }
        return switch decision.kind {
        case .assign(let person, let faces): "naming faces as \(name(person)) (\(faces.count) kept as examples)"
        case .reject(let person, let faces): "\(faces.count) face\(faces.count == 1 ? "" : "s") not being \(name(person))"
        case .rejectPhoto(let person, _): "a photo not having \(name(person)) in it"
        case .merge(let from, let into): "merging \(own(from)) into \(name(into))"
        case .different(let one, let other): "\(side(one)) and \(side(other)) being different people"
        case .ignore(let faces): "ignoring a group (\(faces.count) faces kept as examples)"
        case .undo(let id): "undo of decision \(id)"
        case .rename(_, let from, let to): "renaming \(from) to \(to)"
        }
    }

    /// The people store, with what it refuses said as every command says it (`PoolError`).
    private struct Records {
        let store: any PeopleStore

        func load() throws(PoolError) -> PeopleRecord {
            do throws(PeopleError) { return try store.load() } catch { throw PoolError(error) }
        }

        @discardableResult
        func apply(
            expecting revision: Int? = nil, _ changes: (inout PeopleRecord) throws(PeopleError) -> [PeopleRecord.Applied],
        ) throws(PoolError) -> (record: PeopleRecord, applied: [PeopleRecord.Applied]) {
            do throws(PeopleError) { return try store.apply(expecting: revision, changes) } catch { throw PoolError(error) }
        }

        @discardableResult
        func apply(
            _ changes: [PeopleChange], imported: [ImportedPerson] = [], expecting revision: Int? = nil,
        ) throws(PoolError) -> (record: PeopleRecord, applied: [PeopleRecord.Applied]) {
            do throws(PeopleError) { return try store.apply(changes, imported: imported, expecting: revision) } catch { throw PoolError(error) }
        }

        @discardableResult
        func apply(_ change: PeopleChange, imported: [ImportedPerson] = []) throws(PoolError) -> (record: PeopleRecord, applied: PeopleRecord.Applied) {
            do throws(PeopleError) { return try store.apply(change, imported: imported) } catch { throw PoolError(error) }
        }
    }
}
