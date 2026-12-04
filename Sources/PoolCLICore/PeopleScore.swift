import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolFaces

/// How well a grouping agrees with faces whose person is already known (people named in Photos).
/// It prints counts and scores only: never a name, a photo or a face.
public enum PeopleScore: Sendable {
    public struct Scores: Sendable, Hashable, Codable {
        /// Faces whose person is known.
        public var labelled: Int
        public var people: Int
        /// The share of those faces that are in a group at all.
        public var grouped: Double
        /// Of the pairs of faces sharing a group, the share that are one person.
        public var pairPrecision: Double
        /// Of the pairs of faces of one person, the share that share a group.
        public var pairRecall: Double
        /// B-cubed: the same two questions asked per face and averaged, so a big person counts no more than a small one's faces do.
        public var bCubedPrecision: Double
        public var bCubedRecall: Double
        /// Groups a person's faces are spread over: the middle person, and the worst.
        public var groupsPerPersonMedian: Double
        public var groupsPerPersonMost: Int
    }

    /// `truth` says who each labelled face is; `groups` which group a face is in. A face in no group counts as alone.
    public static func score(truth: [Int64: String], groups: [Int64: Int]) -> Scores {
        var cells = [String: [Int: Int]](), byGroup = [Int: Int](), byPerson = [String: Int]()
        var alone = -1
        for (face, person) in truth {
            let group: Int
            if let known = groups[face] {
                group = known
            } else {
                group = alone
                alone -= 1
            }
            cells[person, default: [:]][group, default: 0] += 1
            byGroup[group, default: 0] += 1
            byPerson[person, default: 0] += 1
        }
        func pairs(_ count: Int) -> Double { Double(count * (count - 1) / 2) }
        var together = 0.0, precision = 0.0, recall = 0.0, spread = [Int]()
        for (person, row) in cells {
            for (group, count) in row {
                together += pairs(count)
                precision += Double(count) * Double(count) / Double(byGroup[group] ?? count)
                recall += Double(count) * Double(count) / Double(byPerson[person] ?? count)
            }
            spread.append(row.keys.filter { $0 > 0 }.count)
        }
        let sameGroup = byGroup.values.reduce(0) { $0 + pairs($1) }, samePerson = byPerson.values.reduce(0) { $0 + pairs($1) }
        let total = Double(max(truth.count, 1))
        spread.sort()
        let middle = spread.isEmpty ? 0 : spread.count % 2 == 1 ? Double(spread[spread.count / 2]) : Double(spread[spread.count / 2 - 1] + spread[spread.count / 2]) / 2
        func rounded(_ value: Double) -> Double { (value * 10_000).rounded() / 10_000 }
        return Scores(
            labelled: truth.count, people: byPerson.count, grouped: rounded(Double(truth.keys.count { groups[$0] != nil }) / total),
            pairPrecision: rounded(sameGroup > 0 ? together / sameGroup : 1), pairRecall: rounded(samePerson > 0 ? together / samePerson : 1),
            bCubedPrecision: rounded(precision / total), bCubedRecall: rounded(recall / total),
            groupsPerPersonMedian: middle, groupsPerPersonMost: spread.last ?? 0)
    }

    public enum Truth: String, Sendable, CaseIterable, Codable {
        /// Faces a source names by where they are in the photo.
        case faces
        /// Photos a source lists for exactly one person that hold exactly one face of any size: with a
        /// second face in the picture, even a small one, the listed person may be the other.
        case photos
        /// The same, taking a folder source's subfolders as the people: for a labelled sample outside Photos.
        case folders
    }

    public struct Run: Sendable, Hashable, Codable {
        public var source: String
        public var options: FaceGrouping.Options
        @_spi(PoolCLI) public var gate: FaceGate
        public var faces: Int
        public var eligible: Int
        public var groups: Int
        public var seconds: Double
        public var scores: Scores
    }

    /// Who each labelled face is, by `truth`.
    @_spi(PoolCLI) public static func labels(store: PhotoStore, faces: [FaceRecord], gate: FaceGate, truth: Truth) throws(PoolError) -> [Int64: String] {
        switch truth {
        case .faces:
            var byPhoto = [Int64: [FaceRecord]]()
            for face in faces { byPhoto[face.photoRow, default: []].append(face) }
            var labels = [Int64: String]()
            for (photoRow, named) in try fromIndex { () throws(IndexError) in try store.namedFaces() } {
                if let match = People.match(named, among: byPhoto[photoRow] ?? []) { labels[match.id] = named.person }
            }
            return labels
        case .photos, .folders:
            let albums = try fromIndex { () throws(IndexError) in try store.photoLabels(kinds: truth == .folders ? ["folder"] : ["person", "me"]) }
            var byPhoto = [Int64: [FaceRecord]]()
            for face in faces { byPhoto[face.photoRow, default: []].append(face) }
            var labels = [Int64: String]()
            for (photoRow, found) in byPhoto where found.count == 1 && gate.mayJoin(found[0]) {
                if let people = albums[photoRow], people.count == 1, let person = people.first { labels[found[0].id] = person }
            }
            return labels
        }
    }

    /// Groups the index's faces of `source` in memory with each setting and scores each grouping.
    /// Nothing is stored, and what the person said is left out: this measures the grouping alone.
    @_spi(PoolCLI) public static func runs(
        store: PhotoStore, source: String?, settings: [FaceGrouping.Options], gate: FaceGate, truth: Truth,
    ) throws(PoolError) -> [Run] {
        let among: [String]
        if let source { among = [source] } else { among = try FaceEmbedders.sources() }
        guard let found = try fromIndex({ () throws(IndexError) in try store.faceSource(among: among) }) else { throw .people(.notIndexed) }
        let faces = try fromIndex { () throws(IndexError) in try store.faces(source: found.source, revision: found.revision) }
        let eligible = Set(faces.filter(gate.admits).map(\.id))
        let joining = Set(faces.filter { gate.mayJoin($0) && !eligible.contains($0.id) }.map(\.id))
        let vectors = try store.faceVectors(source: found.source, revision: found.revision) { eligible.contains($0) }
        let weak = try store.faceVectors(source: found.source, revision: found.revision) { joining.contains($0) }
        let labels = try labels(store: store, faces: faces, gate: gate, truth: truth)
        return settings.map { options in
            let start = ContinuousClock.now
            let groups = FaceGrouping.groups(vectors, weak: weak, options: options)
            var assignment = [Int64: Int]()
            for (number, group) in groups.enumerated() {
                for face in group { assignment[face] = number + 1 }
            }
            return Run(
                source: found.source, options: options, gate: gate, faces: faces.count, eligible: eligible.count, groups: groups.count,
                seconds: (ContinuousClock.now - start).seconds, scores: score(truth: labels, groups: assignment))
        }
    }
}
