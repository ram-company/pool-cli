import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolFacesTesting
@_spi(PoolCLI) import PoolPeopleTesting
import Synchronization
import Testing

@Suite(.hermetic) struct PeopleStoreTests {
    private let anchor = FaceAnchor(photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2))

    @Test func aSaveOverAnotherWritersSaveIsRefusedAndKeepsTheirs() throws {
        for store in [InMemoryPeopleStore(), JSONPeopleStore(url: temporaryURL("people").appendingPathExtension("json"))] as [any PeopleStore] {
            var first = try store.load(), second = try store.load()
            try first.apply(.name(faces: [anchor], name: "Anna", merge: false))
            first.revision += 1
            try store.save(first, replacing: 0)

            try second.apply(.name(faces: [anchor], name: "Bob", merge: false))
            second.revision += 1
            let error = #expect(throws: PeopleError.self) { try store.save(second, replacing: 0) }
            #expect(error.map(PoolError.init)?.code == "people.changed")
            #expect(try store.load().people.map(\.name) == ["Anna"])

            // Through `apply`, the second writer reads the newest record first: both decisions stay.
            try store.apply(.name(faces: [anchor], name: "Bob", merge: false))
            let record = try store.load()
            #expect(record.people.map(\.name) == ["Anna", "Bob"])
            #expect(record.revision == 2)
            #expect(record.decisions.count == 2)
        }
    }

    /// A store where another writer gets in just before this one's first save.
    private final class RacingStore: PeopleStore {
        let inner = InMemoryPeopleStore()
        let rival: PeopleChange
        private let raced = Mutex(false)

        init(rival: PeopleChange) {
            self.rival = rival
        }

        func load() -> PeopleRecord { inner.load() }

        func save(_ record: PeopleRecord, replacing revision: Int) throws(PeopleError) {
            let first = raced.withLock { done in
                defer { done = true }
                return !done
            }
            if first { try inner.apply(rival) }
            try inner.save(record, replacing: revision)
        }
    }

    @Test func aWriterThatLosesTheRaceLooksAgainAtTheNewestRecord() throws {
        let racing = RacingStore(rival: .name(faces: [anchor], name: "Anna", merge: false))
        try racing.apply(.name(faces: [anchor], name: "Bob", merge: false))
        #expect(racing.load().people.map(\.name) == ["Anna", "Bob"])
        #expect(racing.load().revision == 2)

        // The other writer took the same name first: the second look sees it and refuses.
        let taken = RacingStore(rival: .name(faces: [anchor], name: "Bob", merge: false))
        let error = #expect(throws: PeopleError.self) { try taken.apply(.name(faces: [anchor], name: "bob", merge: false)) }
        #expect(error.map(PoolError.init)?.code == "people.name_taken")
        #expect(taken.load().decisions.count == 1)
    }

    @Test func thePeopleFileIsPrivateAndABrokenOneIsNeverReadAsEmpty() throws {
        let url = temporaryURL("people").appendingPathExtension("json")
        let store = JSONPeopleStore(url: url)
        #expect(try store.load() == PeopleRecord())
        try store.apply(.name(faces: [anchor], name: "Anna", merge: false))
        let mode = try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        #expect(mode == 0o600)
        #expect(try store.load().person(named: "anna")?.id == "p1")

        try Data("{ not json".utf8).write(to: url)
        let error = #expect(throws: PeopleError.self) { try store.load() }
        #expect(error.map(PoolError.init)?.code == "people.store_unreadable")
        // A change must not replace the file it could not read.
        #expect(throws: PeopleError.self) { try store.apply(.ignore(faces: [anchor])) }
        #expect(try Data(contentsOf: url) == Data("{ not json".utf8))
    }

    @Test func aNameSomeoneHasIsRefusedUnlessMerged() throws {
        var record = PeopleRecord()
        try record.apply(.name(faces: [anchor], name: "Anna", merge: false))
        let error = #expect(throws: PeopleError.self) { try record.apply(.name(faces: [anchor], name: " anna ", merge: false)) }
        #expect(error.map(PoolError.init)?.code == "people.name_taken")
        #expect(error.map(PoolError.init)?.exitCode == 64)
        let joined = try record.apply(.name(faces: [anchor], name: "ANNA", merge: true))
        #expect(joined.person?.id == "p1")
        #expect(record.people.count == 1)

        // Someone Photos already names counts as taken too, and merging joins the record to them.
        let known = [ImportedPerson(key: "ABCD-1", name: "Robin")]
        let taken = #expect(throws: PeopleError.self) { try record.apply(.name(faces: [anchor], name: "robin", merge: false), imported: known) }
        #expect(taken.map(PoolError.init)?.code == "people.name_taken")
        let adopted = try record.apply(.name(faces: [anchor], name: "robin", merge: true), imported: known)
        #expect(adopted.person?.name == "Robin")
        #expect(record.person(named: "Robin")?.imported == "ABCD-1")
    }

    @Test func aRenameChangesOnlyWhatAPersonGoesByAndUndoPutsTheNameBack() throws {
        var record = PeopleRecord()
        try record.apply(.name(faces: [anchor], name: "Ana", merge: false))
        try record.apply(.name(faces: [anchor], name: "Bob", merge: false))
        let renamed = try record.apply(.rename(.known("p1"), to: " Anna "))
        #expect(renamed.person == Person(id: "p1", name: "Anna") && record.person(named: "anna")?.id == "p1")
        #expect(record.person(named: "Ana") == nil)
        #expect(renamed.decision.kind == .rename(person: "p1", from: "Ana", to: "Anna"))

        // Someone else's name is refused outright, and so is a name that is no change or no name.
        let taken = #expect(throws: PeopleError.self) { try record.apply(.rename(.known("p1"), to: "bob")) }
        #expect(taken.map(PoolError.init)?.code == "query.invalid_argument" && taken.map(PoolError.init)?.message.contains("pool people merge Anna --into Bob") == true)
        #expect(#expect(throws: PeopleError.self) { try record.apply(.rename(.known("p1"), to: "Anna")) }.map(PoolError.init)?.code == "query.invalid_argument")
        #expect(#expect(throws: PeopleError.self) { try record.apply(.rename(.known("p1"), to: "g12")) }.map(PoolError.init)?.code == "query.invalid_argument")
        let known = [ImportedPerson(key: "ABCD-1", name: "Robin")]
        #expect(#expect(throws: PeopleError.self) { try record.apply(.rename(.known("p1"), to: "robin"), imported: known) }.map(PoolError.init)?.code == "query.invalid_argument")
        // Their own name in another case is a rename like any other.
        #expect(try record.apply(.rename(.known("p1"), to: "ANNA")).person?.name == "ANNA")

        // Each undo steps one rename back; taking back an earlier one keeps the later name.
        try record.apply(.rename(.known("p1"), to: "Anna K"))
        #expect(try record.apply(.undo(3)).undone?.id == 3)
        #expect(record.person("p1")?.name == "Anna K")
        try record.apply(.undo(nil))
        #expect(record.person("p1")?.name == "ANNA")
        try record.apply(.undo(nil))
        #expect(record.person("p1")?.name == "Ana")
        #expect(record.people.map(\.name) == ["Ana", "Bob"])
    }

    @Test func undoTakesBackTheLatestDecisionAndThePersonItMade() throws {
        var record = PeopleRecord()
        let nothing = #expect(throws: PeopleError.self) { try record.apply(.undo(nil)) }
        #expect(nothing.map(PoolError.init)?.code == "people.nothing_to_undo")

        try record.apply(.name(faces: [anchor], name: "Anna", merge: false))
        try record.apply(.name(faces: [anchor], name: "Bob", merge: false))
        try record.apply(.merge(from: .known("p2"), into: .known("p1")))
        #expect(record.canonical("p2") == "p1")
        #expect(record.person(named: "Bob") == nil)

        #expect(try record.apply(.undo(nil)).undone?.id == 3)
        #expect(record.canonical("p2") == "p2")
        #expect(try record.apply(.undo(nil)).undone?.id == 2)
        #expect(record.people.map(\.name) == ["Anna"])
        // Decisions are only appended: the undone ones are still in the file.
        #expect(record.decisions.count == 5)
        #expect(record.effective.map(\.id) == [1])
        // A new person never takes an id that was used before.
        #expect(try record.apply(.name(faces: [anchor], name: "Casey", merge: false)).person?.id == "p3")
    }
}

@Suite(.hermetic) struct PeopleTests {
    /// Three people in the index, grouped: 12, 10 and 8 photos.
    private func world() throws -> (world: PeopleWorld, faces: MadeUpFaces) {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.add(person: 3, count: 8, faces: &faces)
        let summary = try world.regroup()
        #expect(summary.groups == 3)
        #expect(summary.grouped == 30)
        return (world, faces)
    }

    @Test func namingAGroupMakesAPersonWhosePhotosSearchFinds() async throws {
        let (world, _) = try world()
        let unnamed = try world.desk.groups(unnamed: true)
        #expect(unnamed.map(\.faces) == [12, 10, 8])
        let outcome = try world.desk.name(try world.group(of: 1), as: "Anna")
        #expect(outcome.message.contains("is Anna"))
        #expect(outcome.next.first?.command == "pool search --person=Anna --limit 20")
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", $0.origin] } == [["Anna", "12", "pool"]])
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [10, 8])
        // `--unnamed` counts fewer groups than `pool status`, which counts every stored group: the listing says both.
        let listing = try world.desk.groupListing(unnamed: true)
        #expect(listing.groups.count == 2 && listing.all == 3)
        #expect(try listing.all == world.store.faceProgress().groups)

        var query = PhotoQuery()
        query.people = ["anna"]
        query.limit = 100
        let found = try await Search(store: world.store, embedding: EmbeddingService(model: .siglip2)).results(for: query).matches.map(\.photo.id)
        #expect(found.count == 12)
        #expect(found.allSatisfy { $0.hasPrefix("photo-1-") })
        #expect(try world.store.membership(ids: ["photo-1-0"])["photo-1-0"]?.people.map(\.name) == ["Anna"])

        query.people = ["nobody"]
        let error = await #expect(throws: PoolError.self) { try await Search(store: world.store, embedding: EmbeddingService(model: .siglip2)).results(for: query) }
        #expect(error?.code == "query.unknown_person")
    }

    @Test func personFiltersKeepTheirDocumentsInSearchesListingsAndShow() async throws {
        let (world, _) = try world()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        var query = PhotoQuery()
        query.people = ["Annna"]
        query.limit = 100
        let searched = await #expect(throws: PoolError.self) { try await Search(store: world.store, embedding: EmbeddingService(model: .siglip2)).results(for: query) }
        #expect(searched.map { Output.envelope($0) } == #"{"error":{"code":"query.unknown_person","hint":"`pool people` lists the names the index knows; spelling counts, case does not.","message":"There is no person called Annna in the index. Close: Anna.","retrySafe":false,"suggestions":["Anna"]},"next":[{"command":"pool people","why":"Lists every person the index knows."}],"schema":"pool.error/1","success":false}"#)
        let listed = #expect(throws: PoolError.self) { try world.store.resolved(query) }
        #expect(listed == searched)

        query.people = ["anna"]
        let resolved = try world.store.resolved(query)
        #expect(resolved.resolution.personRows?.map(\.count) == [12])
        #expect(resolved.resolution.personFaces?.count == 12)
        let shown = try world.store.membership(ids: ["photo-1-0", "photo-2-0"])
        #expect(Output.json(shown["photo-1-0"]) == #"{"albums":[],"described":false,"hasText":false,"people":[{"id":"p1","name":"Anna"}]}"#)
        #expect(shown["photo-2-0"]?.people == [])
    }

    @Test func aloneLeavesOutPhotosThatShowSomeoneElseToo() async throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.add(photo: "together", faces: [
            (FaceBox(x: 0.1, y: 0.3, width: 0.3, height: 0.3), faces.face(around: faces.direction(1), noise: 0.04)),
            (FaceBox(x: 0.6, y: 0.3, width: 0.3, height: 0.3), faces.face(around: faces.direction(2), noise: 0.04)),
        ])
        _ = try world.regroup()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        let search = Search(store: world.store, embedding: EmbeddingService(model: .siglip2))

        var query = PhotoQuery()
        query.people = ["Anna"]
        query.limit = 100
        #expect(Set(try await search.results(for: query).matches.map(\.photo.id)).contains("together"))

        query.alone = true
        let alone = try await search.results(for: query).matches.map(\.photo.id)
        #expect(alone.count == 12 && !alone.contains("together"))

        query.people = []
        let error = await #expect(throws: PoolError.self) { try await search.results(for: query) }
        #expect(error?.code == "query.invalid_argument")
    }

    @Test func aloneNeedsThePhotoReadForFaces() async throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        // Photos names Robin in three photos: one no face pass has read, one read with their face where
        // Photos puts it, one read in which no face was found.
        _ = try world.store.sync([record("unread")], source: "a")
        try world.add(photo: "solo", faces: [(FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4), faces.face(around: faces.direction(1), noise: 0.04))])
        try world.add(photo: "faceless", faces: [])
        let photos = ["unread", "solo", "faceless"]
        try world.store.syncNamedFaces(photos.map { NamedFace(person: "AAAA-1111", name: "Robin", isOwner: false, photo: $0, x: 0.5, y: 0.5) }, source: "a")
        try world.store.syncAlbums([PhotoAlbum(id: "AAAA-1111", title: "Robin", kind: .person, photoIDs: photos)], source: "a")
        let search = Search(store: world.store, embedding: EmbeddingService(model: .siglip2))

        var query = PhotoQuery()
        query.people = ["Robin"]
        query.limit = 100
        #expect(Set(try await search.results(for: query).matches.map(\.photo.id)) == Set(photos))

        query.alone = true
        let alone = try await search.results(for: query)
        #expect(Set(alone.matches.map(\.photo.id)) == ["solo", "faceless"])
        #expect(alone.filterCoverage == [FilterCoverage(filter: .alone, covered: 2, of: 3)])
        #expect(Output.json(alone.filterCoverage.map(FilterCoverageRow.init)) == #"[{"covered":2,"filter":"--alone","job":"pool index --people","of":3}]"#)

        // A second filter that also waits on its job hides a photo from the count only once its job
        // has read the photo: the one whose text was read and holds no such word is out, the unread ones stay.
        try world.store.saveText([(try #require(try world.store.photoRows(ids: ["faceless"])["faceless"]), "open")])
        query.words = ["exit"]
        #expect(try world.store.filterCoverage(for: world.store.resolved(query)) == [
            FilterCoverage(filter: .words, covered: 1, of: 3),
            FilterCoverage(filter: .alone, covered: 1, of: 2),
        ])
        // A blank word names nothing and leaves nothing out.
        query.words = [""]
        #expect(try world.store.filterCoverage(for: world.store.resolved(query)).map(\.filter) == [.alone])
        query.words = []

        try world.add(photo: "unread", faces: [])
        let read = try await search.results(for: query)
        #expect(read.matches.count == 3 && read.filterCoverage.isEmpty)
    }

    @Test func theCommandsRefuseWhatWouldLoseOrConfuseAName() throws {
        let (world, _) = try world()
        let desk = world.desk
        let first = try world.group(of: 1), second = try world.group(of: 2)
        _ = try desk.name(first, as: "Anna")

        func code(_ work: () throws -> PeopleDesk.Outcome) -> String? {
            #expect(throws: PoolError.self) { _ = try work() }?.code
        }
        #expect(code { try desk.name(second, as: "anna") } == "people.name_taken")
        #expect(code { try desk.name(first, as: "Bob") } == "query.invalid_argument")
        #expect(code { try desk.name("g999", as: "Bob") } == "query.unknown_group")
        #expect(code { try desk.name("Anna", as: "Bob") } == "query.unknown_group")
        #expect(code { try desk.merge([second], into: "Nobody") } == "query.unknown_person")
        // One mistyped target stops the whole merge before anything is written.
        #expect(code { try desk.merge([second, "Nobdy"], into: "Anna") } == "query.unknown_person")
        // So does a target that is refused when it is applied: a person cannot be merged into themselves.
        #expect(code { try desk.merge([second, "Anna"], into: "Anna") } == "query.invalid_argument")
        #expect(code { try desk.ignore(first) } == "query.invalid_argument")
        #expect(code { try desk.unignore(second) } == "query.invalid_argument")
        #expect(code { try desk.removeFace("f999999", from: "Anna") } == "people.unknown_face")
        #expect(code { try desk.removePhoto("photo-2-0", from: "Anna") } == "query.invalid_argument")
        #expect(code { try desk.removePhoto("no-such-photo", from: "Anna") } == "not_found")
        #expect(code { try desk.different(first, "Anna") } == "query.invalid_argument")
        // A face of someone else is not Anna's to remove.
        let other = try #require(try world.current().group(Int(second.dropFirst())!)?.faces.first)
        #expect(code { try desk.removeFace("f\(other)", from: "Anna") } == "query.invalid_argument")
        // None of the refusals wrote anything.
        #expect(world.people.load().decisions.count == 1)

        // With --merge the second group is Anna too.
        _ = try desk.name(second, as: "anna", merge: true)
        #expect(try world.photos(of: "Anna") == [1: 12, 2: 10])
    }

    @Test func aMergeAndARemovalSurviveNewPhotosAndAnotherGrouping() throws {
        let (world, made) = try world()
        var faces = made
        let desk = world.desk
        _ = try desk.name(try world.group(of: 1), as: "Anna")
        _ = try desk.merge([try world.group(of: 2)], into: "Anna")
        let anna = try #require(try world.current().person(matching: "Anna"))
        let removed = try #require(anna.faces.first { try world.current().faces[$0]?.photo == "photo-2-3" })
        _ = try desk.removeFace("f\(removed)", from: "Anna")
        _ = try desk.removePhoto("photo-1-5", from: "Anna")
        #expect(try world.photos(of: "Anna") == [1: 11, 2: 9])

        // More photos of all three arrive and everything is grouped again.
        try world.add(person: 1, count: 6, from: 12, faces: &faces)
        try world.add(person: 2, count: 6, from: 10, faces: &faces)
        try world.add(person: 3, count: 6, from: 8, faces: &faces)
        #expect(try world.regroup().grouped == 48)
        #expect(try world.photos(of: "Anna") == [1: 17, 2: 15])
        let after = try world.current()
        let annaAfter = try #require(after.person(matching: "Anna"))
        #expect(!annaAfter.faces.contains { after.faces[$0]?.photo == "photo-2-3" || after.faces[$0]?.photo == "photo-1-5" })
        // The third person was never named and stays a group of their own.
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [14])
    }

    @Test func namesFindTheirFacesAgainInARebuiltIndex() throws {
        let (old, _) = try world()
        _ = try old.desk.name(try old.group(of: 1), as: "Anna")
        _ = try old.desk.merge([try old.group(of: 2)], into: "Anna")
        let removed = try #require(try old.current().person(matching: "Anna")?.faces.first { try old.current().faces[$0]?.photo == "photo-1-4" })
        _ = try old.desk.removeFace("f\(removed)", from: "Anna")
        _ = try old.desk.ignore(try old.group(of: 3))

        // A new index of the same photos: other rows, other face numbers, boxes a little off, other vectors.
        let rebuilt = try PeopleWorld(people: old.people)
        var faces = MadeUpFaces(seed: 1234)
        try rebuilt.add(person: 3, count: 8, faces: &faces, shift: 0.02)
        try rebuilt.add(person: 2, count: 10, faces: &faces, shift: -0.02)
        try rebuilt.add(person: 1, count: 12, faces: &faces, shift: 0.03)
        // Before any grouping, the faces the person pointed at are already theirs: anchors alone carry the names.
        #expect(try rebuilt.photos(of: "Anna") == [1: 11, 2: 10])
        try rebuilt.regroup()
        #expect(try rebuilt.photos(of: "Anna") == [1: 11, 2: 10])
        let current = try rebuilt.current()
        #expect(current.groups.filter(\.ignored).map(\.faces.count) == [8])
        #expect(try rebuilt.desk.groups(unnamed: true).isEmpty)
    }

    @Test func twoFacesInOnePhotoKeepTheirOwnNamesInARebuiltIndex() throws {
        let (old, made) = try world()
        var faces = made
        let left = FaceBox(x: 0.05, y: 0.3, width: 0.3, height: 0.3), right = FaceBox(x: 0.6, y: 0.3, width: 0.3, height: 0.3)
        try old.add(photo: "photo-both", faces: [(left, faces.face(of: 1)), (right, faces.face(of: 2))])
        try old.regroup()
        _ = try old.desk.name(try old.group(of: 1), as: "Anna")
        _ = try old.desk.name(try old.group(of: 2), as: "Bob")

        // The same photo read again: the faces come in the other order, each box a little off.
        let rebuilt = try PeopleWorld(people: old.people)
        var other = MadeUpFaces(seed: 99)
        func moved(_ box: FaceBox) -> FaceBox { FaceBox(x: box.x + 0.03, y: box.y - 0.02, width: box.width, height: box.height) }
        try rebuilt.add(photo: "photo-both", faces: [(moved(right), other.face(of: 2)), (moved(left), other.face(of: 1))])
        let current = try rebuilt.current()
        func sides(_ name: String) throws -> [Double] {
            try #require(current.person(matching: name)).faces.compactMap { current.faces[$0]?.box.x }
        }
        #expect(try sides("Anna").map { $0 < 0.5 } == [true])
        #expect(try sides("Bob").map { $0 > 0.5 } == [true])
    }

    @Test func anAnchorFindsOnlyTheFaceAtItsPlaceInItsPhoto() {
        let face = FaceRecord(id: 7, photoRow: 1, photo: "a", box: FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4), pixels: 200)
        let anchors = People.Anchors([face], resolving: [
            FaceAnchor(photo: "a", box: FaceBox(x: 0.33, y: 0.28, width: 0.4, height: 0.4)),
            FaceAnchor(photo: "a", box: FaceBox(x: 0.6, y: 0.3, width: 0.4, height: 0.4)), FaceAnchor(photo: "b", box: face.box),
        ])
        #expect(anchors.face(at: FaceAnchor(photo: "a", box: FaceBox(x: 0.33, y: 0.28, width: 0.4, height: 0.4))) == 7)
        // Another place in the photo, or the same place in another photo, is another face.
        #expect(anchors.face(at: FaceAnchor(photo: "a", box: FaceBox(x: 0.6, y: 0.3, width: 0.4, height: 0.4))) == nil)
        #expect(anchors.face(at: FaceAnchor(photo: "b", box: face.box)) == nil)
    }

    @Test func oneFaceGivenToAPersonDoesNotTakeItsGroupAlong() throws {
        let (world, _) = try world()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        let second = try #require(try world.current().group(Int(try world.group(of: 2).dropFirst())!))
        _ = try world.desk.merge(["f\(second.faces[0])"], into: "Anna")
        #expect(try world.photos(of: "Anna") == [1: 12, 2: 1])
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [10, 8])
    }

    @Test func twoNamedPeopleWhoComeOutAsOneGroupAreDividedAgain() throws {
        let (old, _) = try world()
        _ = try old.desk.name(try old.group(of: 1), as: "Anna")
        _ = try old.desk.name(try old.group(of: 2), as: "Bob")

        // Read again by a model that can barely tell the two apart: their faces are all neighbours.
        let rebuilt = try PeopleWorld(people: old.people)
        var faces = MadeUpFaces(seed: 5)
        try rebuilt.add(person: 1, count: 12, faces: &faces, noise: 0.01)
        try rebuilt.add(person: 2, count: 10, faces: &faces, noise: 0.01, around: faces.between(1, 2, share: 0.1))
        #expect(try People.regroup(store: rebuilt.store, record: PeopleRecord()).groups == 1)
        #expect(try rebuilt.regroup().groups == 2)
        #expect(try rebuilt.photos(of: "Anna") == [1: 12])
        #expect(try rebuilt.photos(of: "Bob") == [2: 10])
    }

    @Test func aNameOutlivesThePhotosItWasGivenOn() throws {
        let (world, _) = try world()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        // Every photo Anna is in leaves the library.
        _ = try world.store.sync(try world.store.allRecords().filter { !$0.id.hasPrefix("photo-1-") }, source: "a")
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", "\($0.faces)"] } == [["Anna", "0", "0"]])
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [10, 8])
        #expect(try world.desk.undo().message.contains("naming faces as Anna"))
        #expect(try world.desk.list().isEmpty)
    }

    @Test func peopleSaidToBeDifferentAreNotMergedOrSuggested() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        // Two people who look alike: each a tight group, the two centres close enough to merge.
        try world.add(person: 1, count: 10, faces: &faces, noise: 0.01)
        try world.add(person: 9, count: 10, faces: &faces, noise: 0.01, around: faces.between(1, 2, share: 0.22))
        let merging = FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.9)
        let apart = FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.999)
        #expect(try People.regroup(store: world.store, record: world.people.load(), options: merging).groups == 1)
        #expect(try People.regroup(store: world.store, record: world.people.load(), options: apart).groups == 2)

        _ = try world.desk.different(try world.group(of: 1), try world.group(of: 9))
        #expect(try People.regroup(store: world.store, record: world.people.load(), options: merging).groups == 2)
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        #expect(try world.current().likenesses(store: world.store, record: world.people.load(), atLeast: 0.5).isEmpty)

        // Without the "different", the look-alike group is offered as Anna.
        _ = try world.desk.undo()
        _ = try world.desk.undo()
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        #expect(try world.current().likenesses(store: world.store, record: world.people.load(), atLeast: 0.5).values.map(\.name) == ["Anna"])
    }

    @Test func ignoringHidesAGroupUntilItIsBroughtBackAndUndoTakesChangesBackInOrder() throws {
        let (world, _) = try world()
        let desk = world.desk
        let third = try world.group(of: 3)
        _ = try desk.ignore(third)
        #expect(try desk.groups(unnamed: true).map(\.faces) == [12, 10])
        #expect(try desk.groups().count == 3)
        _ = try desk.unignore(third)
        #expect(try desk.groups(unnamed: true).map(\.faces) == [12, 10, 8])

        _ = try desk.name(try world.group(of: 1), as: "Anna")
        _ = try desk.merge([try world.group(of: 2)], into: "Anna")
        #expect(try world.photos(of: "Anna") == [1: 12, 2: 10])
        #expect(try desk.undo().message.contains("naming faces as Anna"))
        #expect(try world.photos(of: "Anna") == [1: 12])
        // The second undo takes the person out with the only decision about them, and still says the name.
        #expect(try desk.undo().message == "Took back: naming faces as Anna (12 kept as examples).")
        #expect(try desk.list().isEmpty)
        #expect(world.people.load().people.isEmpty)
    }

    @Test func namesFromPhotosAreSuggestionsThatTheOwnersWordBeats() throws {
        let (world, _) = try world()
        // Photos names the first person "Sam" in nine photos by where the face is, and the second "Robin" in two photos without a place.
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums([
            PhotoAlbum(id: "AAAA-1111", title: "Sam", kind: .person, photoIDs: (0..<9).map { "photo-1-\($0)" }),
            PhotoAlbum(id: "BBBB-2222", title: "Robin", kind: .me, photoIDs: ["photo-2-0", "photo-2-1"]),
        ], source: "a")

        // The whole group takes the name most of its named faces carry: twelve photos, not nine.
        var people = try world.desk.list()
        #expect(people.map { [$0.name, $0.kind, $0.origin, "\($0.photos)"] } == [["Sam", "person", "photos", "12"], ["Robin", "me", "photos", "2"]])
        let group = try world.group(of: 1)
        #expect(try world.desk.groups().first { $0.id == group }.map { [$0.person ?? "", "\($0.suggested)"] } == ["Sam", "true"])
        #expect(try world.current().person(matching: "me")?.name == "Robin")

        // Confirming the suggestion needs no --merge; another name for the group beats Photos.
        #expect(#expect(throws: PoolError.self) { _ = try world.desk.name(try world.group(of: 2), as: "sam") }?.code == "people.name_taken")
        _ = try world.desk.name(group, as: "Sam")
        people = try world.desk.list()
        #expect(people.first.map { [$0.name, $0.origin, "\($0.photos)"] } == ["Sam", "both", "12"])
        _ = try world.desk.undo()
        _ = try world.desk.name(group, as: "Jordan")
        people = try world.desk.list()
        #expect(people.map { [$0.name, "\($0.photos)"] } == [["Jordan", "12"], ["Robin", "2"], ["Sam", "0"]])

        // The owner says a photo Photos lists is not Robin.
        _ = try world.desk.removePhoto("photo-2-1", from: "me")
        #expect(try world.current().person(matching: "Robin")?.photoRows.count == 1)
    }

    @Test func renamingKeepsAPersonsPhotosAndReachesSomeoneOnlyPhotosNames() throws {
        let (world, _) = try world()
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums([PhotoAlbum(id: "AAAA-1111", title: "Sam", kind: .person, photoIDs: (0..<9).map { "photo-1-\($0)" })], source: "a")
        _ = try world.desk.name(try world.group(of: 2), as: "Jordon")

        #expect(try world.desk.rename("Jordon", to: "Jordan").message == "Jordon is Jordan now.")
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", $0.origin] } == [["Sam", "12", "photos"], ["Jordan", "10", "pool"]])
        #expect(try world.photos(of: "Jordan") == [2: 10])
        #expect(#expect(throws: PoolError.self) { _ = try world.desk.rename("Jordan", to: "sam") }?.message.contains("--into Sam") == true)
        #expect(#expect(throws: PoolError.self) { _ = try world.desk.rename("Nobody", to: "X") }?.code == "query.unknown_person")

        // Someone only Photos names is met by the record on the way, under Photos' own id, and keeps every photo.
        _ = try world.desk.rename("Sam", to: "Samí")
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", $0.origin] } == [["Samí", "12", "both"], ["Jordan", "10", "pool"]])
        #expect(try world.desk.groups().first { $0.id == (try world.group(of: 1)) }.map { [$0.person ?? "", $0.personID ?? ""] } == ["Samí", "p2"])
        #expect(try world.desk.undo().message == "Took back: renaming Sam to Samí.")
        #expect(try world.desk.list().map { [$0.name, $0.origin] } == [["Sam", "photos"], ["Jordan", "pool"]])
        #expect(world.people.load().people.map(\.name) == ["Jordan"])
    }

    @Test func someonePhotosNamesCanBeMergedIntoAnotherPersonAndBack() throws {
        let (world, _) = try world()
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums([PhotoAlbum(id: "AAAA-1111", title: "Sam", kind: .person, photoIDs: (0..<9).map { "photo-1-\($0)" })], source: "a")
        _ = try world.desk.name(try world.group(of: 2), as: "Jordan")

        _ = try world.desk.merge(["Sam"], into: "Jordan")
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", $0.origin] } == [["Jordan", "22", "both"]])
        #expect(try world.desk.undo().message == "Took back: merging Sam into Jordan.")
        // Sam is again someone only Photos names: the record keeps no trace of the merge.
        #expect(try world.desk.list().map { [$0.name, "\($0.photos)", $0.origin] } == [["Sam", "12", "photos"], ["Jordan", "10", "pool"]])
        #expect(world.people.load().people.map(\.name) == ["Jordan"])
    }

    @Test func twoPeoplePhotosCallsTheSameAreToldApartByTheirOwnIDs() throws {
        let (world, _) = try world()
        try world.store.syncAlbums([
            PhotoAlbum(id: "AAAA-1111", title: "Alex", kind: .person, photoIDs: ["photo-1-0", "photo-1-1", "photo-1-2"]),
            PhotoAlbum(id: "BBBB-2222", title: "Alex", kind: .person, photoIDs: ["photo-2-0", "photo-2-1"]),
        ], source: "a")
        let people = try world.desk.list()
        #expect(people.map(\.photos) == [3, 2])
        // A change by id reaches the second Alex, not the first one of that name.
        _ = try world.desk.removePhoto("photo-2-0", from: people[1].id)
        #expect(try world.desk.list().map(\.photos).sorted() == [1, 3])
        #expect(world.people.load().people.map(\.imported) == ["BBBB-2222"])
    }

    @Test func ignoringAGroupBeatsTheNamePhotosSuggestsForIt() throws {
        let (world, _) = try world()
        let named = (0..<9).map { NamedFace(person: "AAAA-1111", name: "Sam", isOwner: false, photo: "photo-1-\($0)", x: 0.5, y: 0.5) }
        try world.store.syncNamedFaces(named, source: "a")
        let group = try world.group(of: 1)
        #expect(try world.desk.groups().first { $0.id == group }?.person == "Sam")
        _ = try world.desk.ignore(group)
        #expect(try world.desk.groups().first { $0.id == group }.map { [$0.person ?? "", "\($0.ignored)"] } == ["", "true"])
        #expect(try world.desk.list().first { $0.name == "Sam" }?.photos == 0)
        _ = try world.desk.unignore(group)
        #expect(try world.desk.groups().first { $0.id == group }?.person == "Sam")

        // A name taken off someone in Photos goes with the next sync, faces included.
        try world.store.syncNamedFaces([], source: "a")
        #expect(try world.desk.list().isEmpty)
        #expect(try world.desk.groups(unnamed: true).count == 3)
    }

    @Test func theModelAPassReadWithIsTheOneGroupsAreMadeFrom() throws {
        let (world, made) = try world()
        var faces = made
        // A second model reads only the first person's photos.
        for index in 0..<12 {
            let row = try #require(try world.store.photoRows(ids: ["photo-1-\(index)"]).values.first)
            let vector = FaceVector(source: "sface", revision: "r1", confidence: nil, values: faces.face(of: 1))
            try world.store.saveFaces([(row, [FoundFace(
                box: FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4), pixels: 200, quality: 0.6, roll: 0, yaw: 0, pitch: 0, sharpness: 300,
                eyeOpenness: 0.25, vector: vector)])], source: "sface", revision: "r1")
        }
        let options = FaceGrouping.Options(link: 0.85, accept: 0.6, merge: 0.99)
        #expect(try People.regroup(store: world.store, record: PeopleRecord(), source: "sface", options: options).groups == 1)
        #expect(try world.store.groupingSource()?.source == "sface")
        #expect(try world.current().groups.map(\.faces.count) == [12])
        // Vectors of the two models never meet: going back to the first model gives its three groups again.
        #expect(try People.regroup(store: world.store, record: PeopleRecord(), source: madeUpSource).groups == 3)
        #expect(try world.store.groupingSource()?.source == madeUpSource)
        // A model grouping never reads is not taken up, whatever a pass names.
        #expect(try People.regroup(store: world.store, record: PeopleRecord(), source: "feature-print").source == madeUpSource)
    }

    @Test func aGroupIsGAndDigitsAFaceFAndDigitsAndAnythingElseAPerson() {
        #expect(PeopleDesk.Target("g12") == .group(12))
        #expect(PeopleDesk.Target("f340") == .face(340))
        for text in ["g+12", "g-1", "g", "f", "g1a", "Greg", "f 3", "G12"] { #expect(PeopleDesk.Target(text) == .person(text)) }
    }

    @Test func aQueryThatNamesPeopleWithoutBeingResolvedMatchesNobody() throws {
        let (world, _) = try world()
        try world.store.rebuildEvents()
        var query = PhotoQuery()
        #expect(try !world.store.events(query, limit: 10).events.isEmpty)
        query.people = ["Anna"]
        #expect(try world.store.events(query, limit: 10).events.isEmpty)
    }

    @Test func aPhotoPhotosListsWithoutAFaceOfOursCanStillBeTakenFromAPerson() throws {
        let (world, _) = try world()
        _ = try world.store.sync(try world.store.allRecords() + [record("photo-5-0")], source: "a")
        try world.store.syncAlbums([PhotoAlbum(id: "BBBB-2222", title: "Robin", kind: .me, photoIDs: ["photo-2-0", "photo-5-0"])], source: "a")
        #expect(try world.current().person(matching: "me")?.photoRows.count == 2)
        _ = try world.desk.removePhoto("photo-5-0", from: "me")
        #expect(try world.current().person(matching: "me")?.photoRows.count == 1)
        var query = PhotoQuery()
        query.people = ["me"]
        #expect(try world.store.resolved(query).resolution.personRows?.first?.count == 1)
    }

    @Test func aPoorFaceIsStoredButShapesNoGroup() throws {
        let (world, made) = try world()
        var faces = made
        // Ten dim, blurred faces of a fourth person: enough for a group, were they good enough.
        for index in 0..<10 {
            try world.add(photo: "photo-4-\(index)", faces: [(FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4), faces.face(of: 4))], quality: 0.1)
        }
        let summary = try world.regroup()
        #expect(summary.faces == 40)
        #expect(summary.eligible == 30)
        #expect(summary.groups == 3)
        // A looser gate lets them in without reading a photo again.
        #expect(try People.regroup(store: world.store, record: world.people.load(), gate: FaceGate(minimumQuality: 0.05)).groups == 4)
    }

    @Test func aSheetShowsBestShotsFirstAndTheOddFaceLast() throws {
        let (world, _) = try world()
        let group = try world.group(of: 1)
        let rows = try world.desk.sheetFaces(for: [group], count: 6)
        #expect(rows.count == 6)
        #expect(rows.map(\.row.label) == ["1", "2", "3", "4", "5", "6 ?"])
        #expect(rows.last?.row.outlier == true)
        #expect(Set(rows.map(\.row.face)).count == 6)
        let two = try world.desk.sheetFaces(for: [group, try world.group(of: 2)], count: 3)
        #expect(two.map(\.row.label).first == "\(group) 1")
        #expect(#expect(throws: PoolError.self) { _ = try world.desk.sheetFaces(for: ["g404"]) }?.code == "query.unknown_group")
        // Two faces each at least: past 24 targets some would name cells the sheet does not have.
        #expect(try world.desk.sheetFaces(for: Array(repeating: group, count: 24)).count <= Images.maximumSheetCount)
        #expect(#expect(throws: PoolError.self) { _ = try world.desk.sheetFaces(for: Array(repeating: group, count: 25)) }?.code == "query.invalid_argument")
    }

    @Test func aSecondReadKeepsEachFacesRowAndASecondModelsVectorsStayApart() throws {
        let (world, _) = try world()
        let before = try world.store.faces(source: madeUpSource, revision: "1")
        let row = try #require(try world.store.photoRows(ids: ["photo-1-0"])["photo-1-0"])
        let other = FaceVector(source: "sface", revision: "r1", confidence: nil, values: [1, 0, 0, 0])
        try world.store.saveFaces([(row, [FoundFace(
            box: FaceBox(x: 0.31, y: 0.31, width: 0.4, height: 0.4), pixels: 210, quality: 0.7, roll: 0, yaw: 0, pitch: 0, sharpness: 300,
            eyeOpenness: 0.25, vector: other)])], source: "sface", revision: "r1")
        #expect(try world.store.faces(source: madeUpSource, revision: "1").map(\.id) == before.map(\.id))
        #expect(try world.store.faceVectors(source: "sface", revision: "r1").ids.count == 1)
        #expect(try world.store.faceVectors(source: madeUpSource, revision: "1").ids.count == 30)
        // Grouping stays with the model it last used until a pass says otherwise.
        #expect(try world.store.groupingSource()?.source == madeUpSource)
        #expect(try world.store.pendingFaces(PhotoQuery(), source: "sface", revision: "r1", after: nil, limit: 100).count == 29)
        #expect(try world.store.pendingFaces(PhotoQuery(), source: madeUpSource, revision: "2", after: nil, limit: 100).count == 30)

        // An edited photo loses its faces and is read again.
        var edited = record("photo-1-0")
        edited.contentSignature = "2"
        _ = try world.store.sync(try world.store.allRecords().map { $0.id == edited.id ? edited : $0 }, source: "a")
        #expect(try world.store.faces(source: madeUpSource, revision: "1").count == 29)
        #expect(try world.store.pendingFaces(PhotoQuery(), source: madeUpSource, revision: "1", after: nil, limit: 100).map(\.record.id) == ["photo-1-0"])
    }
}
