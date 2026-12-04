import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolFacesTesting
@_spi(PoolCLI) import PoolPeopleTesting
import Synchronization
import Testing
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolFaces
@_spi(PoolCLI) import PoolIndexSQLite

let madeUpSource = FaceEmbedders.appleSourceID

/// An index with made-up photos and faces, and the people store it reads names from.
struct PeopleWorld {
    let store: PhotoStore
    let people: InMemoryPeopleStore
    var desk: PeopleDesk { PeopleDesk(store: store) }

    /// `wrapping` puts another store in front of the one the tests read, to make it misbehave.
    init(people: InMemoryPeopleStore = InMemoryPeopleStore(), wrapping: ((InMemoryPeopleStore) -> any PeopleStore)? = nil) throws {
        self.people = people
        store = try PhotoStore(url: temporaryURL("people"), signature: "test", people: wrapping?(people) ?? people)
    }

    /// Adds one photo per face, `photo-<person>-<index>`, with the face in the middle of it.
    /// `shift` moves every box a little, as a second read of the same photos would.
    /// `around` gives the faces another direction than the person's own: someone who looks like someone else.
    func add(person: Int, count: Int, from first: Int = 0, faces: inout MadeUpFaces, shift: Double = 0, noise: Float = 0.04, around: [Float]? = nil) throws {
        for index in first..<first + count {
            let box = FaceBox(x: 0.3 + shift, y: 0.3 + shift, width: 0.4, height: 0.4)
            try add(photo: "photo-\(person)-\(index)", faces: [(box, faces.face(around: around ?? faces.direction(person), noise: noise))])
        }
    }

    /// Adds one photo with these faces in it.
    func add(photo: String, faces: [(box: FaceBox, vector: [Float])], quality: Double = 0.6) throws {
        _ = try store.sync(try store.allRecords() + [record(photo)], source: "a")
        let row = try #require(try store.photoRows(ids: [photo])[photo])
        try store.saveFaces([(row, faces.map { face in
            FoundFace(
                box: face.box, pixels: 200, quality: quality, roll: 0, yaw: 0, pitch: 0, sharpness: 300, eyeOpenness: 0.25,
                vector: FaceVector(source: madeUpSource, revision: "1", confidence: 0.9, values: face.vector))
        })], source: madeUpSource, revision: "1")
    }

    /// Groups the faces the way `pool index --people` does: with the settings tuned for the source.
    @discardableResult
    func regroup() throws -> People.GroupingSummary {
        try People.regroup(store: store, record: people.load())
    }

    func current() throws -> People {
        try People.current(store: store)
    }

    /// The group holding most of `person`'s photos, as the commands name it.
    func group(of person: Int) throws -> String {
        let current = try current()
        let best = current.groups.max { one, other in
            func share(_ group: People.GroupView) -> Int { group.faces.count { current.faces[$0]?.photo.hasPrefix("photo-\(person)-") == true } }
            return share(one) < share(other)
        }
        return "g\(try #require(best).id)"
    }

    /// Which made-up people's photos `name` is in, with how many of each.
    func photos(of name: String) throws -> [Int: Int] {
        let current = try current()
        let person = try #require(current.person(matching: name))
        var counts = [Int: Int]()
        for face in person.faces {
            let parts = try #require(current.faces[face]).photo.split(separator: "-")
            counts[Int(parts[1])!, default: 0] += 1
        }
        return counts
    }
}

extension PhotoStore {
    func allRecords() throws -> [PhotoRecord] {
        var records = [PhotoRecord]()
        try scan(PhotoQuery(), withVectors: false) { record, _ in records.append(record) }
        return records
    }
}
