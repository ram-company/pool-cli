import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolFacesTesting
@_spi(PoolCLI) import PoolPeople
@_spi(PoolCLI) import PoolPeopleTesting
import Synchronization
import Testing

@Suite(.hermetic) struct PeopleRulesTests {
    private func face(_ id: Int64, photo: String, x: Double, row: Int64 = 1) -> FaceRecord {
        FaceRecord(id: id, photoRow: row, photo: photo, box: FaceBox(x: x, y: 0.3, width: 0.3, height: 0.3), pixels: 200)
    }

    private func anchor(_ photo: String, x: Double) -> FaceAnchor {
        FaceAnchor(photo: photo, box: FaceBox(x: x, y: 0.3, width: 0.3, height: 0.3))
    }

    private func faceIDs(of person: Int, in world: PeopleWorld, first count: Int) throws -> [String] {
        let faces = try world.current().faces.values
        return (0..<count).map { index in "f\(faces.first { $0.photo == "photo-\(person)-\(index)" }!.id)" }
    }

    private func namePhotos(_ world: PeopleWorld, _ people: [(key: String, name: String, person: Int, count: Int)]) throws {
        let named = people.flatMap { entry in
            (0..<entry.count).map { NamedFace(person: entry.key, name: entry.name, isOwner: false, photo: "photo-\(entry.person)-\($0)", x: 0.5, y: 0.5) }
        }
        try world.store.syncNamedFaces(named, source: "a")
        try world.store.syncAlbums(people.map { entry in
            PhotoAlbum(id: entry.key, title: entry.name, kind: .person, photoIDs: (0..<entry.count).map { "photo-\(entry.person)-\($0)" })
        }, source: "a")
    }

    @Test func aMissingModelSaysToInstallThatModel() {
        #expect(PoolError.people(.faceModelNotInstalled("desertant")).next.map(\.command) == ["pool people models install desertant"])
        #expect(PoolError.people(.faceModelNotInstalled("desertant")).hint?.contains("pool people models install desertant") == true)
        #expect(PoolError.people(.noFaceModel).next.map(\.command) == ["pool people models install sface"])
    }

    @Test func theOpenModelAPassFallsBackToIsTheFirstInstalledInCatalogOrder() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "pool-open-model-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        func install(_ id: String, manifest: String, marked: Bool) throws {
            let folder = directory.appending(path: "FaceModels/\(id)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(manifest.utf8).write(to: folder.appending(path: "pool-face-model.json"))
            if marked { try Data().write(to: folder.appending(path: ".complete")) }
        }
        let host = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: PoolConfig.standard(directory: directory))
        #expect(try host.openFaceModel() == nil)
        // A manifest without the completion mark is no installed model.
        try install("sface", manifest: #"{"id": "sface", "inputSize": 0, "dimension": 128}"#, marked: false)
        #expect(try host.openFaceModel() == nil)
        try install("auraface", manifest: #"{"format": "pool-face-model/9", "id": "auraface", "inputSize": 112, "dimension": 512}"#, marked: true)
        #expect(throws: FaceModelError.unreadable("pool-face-model.json is pool-face-model/9, which this pool does not read")) { try host.openFaceModel() }
        // The first in catalog order wins, and its failure is reported though a later one is installed.
        try install("sface", manifest: #"{"id": "sface", "inputSize": 0, "dimension": 128}"#, marked: true)
        #expect(throws: FaceModelError.unreadable("pool-face-model.json has no sizes")) { try host.openFaceModel() }
    }

    @Test func resolvePicksTheHostsOwnEmbedder() throws {
        // The host's own config: no open model is installed in the test data folder.
        let config = PoolConfig.standard(directory: PoolData.directory)
        let host = HostInternals(photoLibrary: nil, appleFaceEmbedder: { FixedFaceEmbedder(source: FaceEmbedders.appleSourceID) }, config: config)
        #expect(try FaceEmbedding(embedders: host.faces, openModel: host.openFaceModel).source == FaceEmbedders.appleSourceID)
        #expect(try FaceEmbedding(model: FaceEmbedders.apple, embedders: host.faces, openModel: host.openFaceModel).source == FaceEmbedders.appleSourceID)
        let without = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: config)
        #expect(throws: PoolError.people(.noFaceModel)) { try FaceEmbedding(model: FaceEmbedders.apple, embedders: without.faces, openModel: without.openFaceModel) }
        #expect(throws: PoolError.people(.noFaceModel)) { try FaceEmbedding(embedders: without.faces, openModel: without.openFaceModel) }
        #expect(throws: PoolError.people(.faceModelNotInstalled("sface"))) { try FaceEmbedding(model: "SFace", embedders: without.faces, openModel: without.openFaceModel) }
        // The benchmark's baseline makes vectors nothing groups, so a pass cannot ask for it.
        #expect(#expect(throws: PoolError.self) { try FaceEmbedding(model: "feature-print", embedders: without.faces, openModel: without.openFaceModel) }?.code == "query.invalid_argument")
    }

    @Test func theOpenModelIsAskedForOnlyWithoutMacOSsOwnAndWithoutAnID() throws {
        let apple = FaceEmbedders(appleEmbedder: { FixedFaceEmbedder(source: FaceEmbedders.appleSourceID) })
        let none = FaceEmbedders(appleEmbedder: { nil })
        var asked = 0
        let open = { () throws(FaceModelError) -> (any FaceEmbedder)? in
            asked += 1
            return FixedFaceEmbedder(source: "sface")
        }
        #expect(try FaceEmbedding(embedders: apple, openModel: open).source == FaceEmbedders.appleSourceID)
        #expect(try FaceEmbedding(model: "apple", embedders: apple, openModel: open).source == FaceEmbedders.appleSourceID)
        #expect(throws: PoolError.people(.faceModelNotInstalled("auraface"))) { try FaceEmbedding(model: "auraface", embedders: none, openModel: open) }
        #expect(throws: PoolError.people(.noFaceModel)) { try FaceEmbedding(model: "apple", embedders: none, openModel: open) }
        #expect(asked == 0)
        #expect(try FaceEmbedding(embedders: none, openModel: open).source == "sface")
        #expect(asked == 1)
        #expect(throws: PoolError.people(.noFaceModel)) {
            try FaceEmbedding(embedders: none) { () throws(FaceModelError) -> (any FaceEmbedder)? in nil }
        }
        #expect(throws: PoolError.model(.loadFailed("pool-face-model.json has no sizes"))) {
            try FaceEmbedding(embedders: none) { () throws(FaceModelError) -> (any FaceEmbedder)? in throw .unreadable("pool-face-model.json has no sizes") }
        }
    }

    @Test func notThisPersonTakesThePhotosNameOffTheWholeGroup() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.regroup()
        try namePhotos(world, [("AAAA-1111", "Anna", 1, 3)])
        #expect(try world.photos(of: "Anna") == [1: 12])
        // The three faces the name came from are not Anna: the nine it spread to are not either.
        for face in try faceIDs(of: 1, in: world, first: 3) { _ = try world.desk.removeFace(face, from: "Anna") }
        let current = try world.current()
        #expect(current.groups.map { [$0.person ?? "nobody", "\($0.suggested)"] } == [["nobody", "false"]])
        #expect(try #require(current.person(matching: "Anna")).faces.isEmpty)
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [12])
    }

    @Test func twoAnchorsInOnePhotoNeverLandOnOneFace() {
        // Two people side by side, each anchored. Read again, both boxes moved left: on its own,
        // Anna's anchor fits Bob's new box better than her own.
        let found = [face(1, photo: "a", x: 0.11), face(2, photo: "a", x: 0.24)]
        let anna = anchor("a", x: 0.20), bob = anchor("a", x: 0.26)
        #expect(found[1].box.overlap(anna.box) > found[0].box.overlap(anna.box))
        let anchors = People.Anchors(found, resolving: [anna, bob, anna])
        #expect(anchors.face(at: anna) == 1)
        #expect(anchors.face(at: bob) == 2)
        // Two anchors that fit the only face equally well: neither takes it.
        let tied = People.Anchors([face(3, photo: "b", x: 0.30)], resolving: [anchor("b", x: 0.25), anchor("b", x: 0.35)])
        #expect(tied.face(at: anchor("b", x: 0.25)) == nil)
        #expect(tied.face(at: anchor("b", x: 0.35)) == nil)
    }

    @Test func aMergeTakenBackDoesNotLeaveOnePersonsFacesUnderTheOthersName() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        // Two people who look alike, 30 faces each: more than a decision keeps as examples.
        try world.add(person: 1, count: 30, faces: &faces, noise: 0.01)
        try world.add(person: 9, count: 30, faces: &faces, noise: 0.01, around: faces.between(1, 2, share: 0.22))
        let apart = FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.999)
        let merging = FaceGrouping.Options(link: 0.98, minimumNeighbours: 3, accept: 0.6, merge: 0.9)
        try People.regroup(store: world.store, record: world.people.load(), options: apart)
        _ = try world.desk.name(try world.group(of: 1), as: "Anna")
        _ = try world.desk.name(try world.group(of: 9), as: "Bob")
        _ = try world.desk.merge(["Bob"], into: "Anna")
        #expect(try People.regroup(store: world.store, record: world.people.load(), options: merging).groups == 1)
        #expect(try world.photos(of: "Anna") == [1: 30, 9: 30])

        // The merge is taken back; the faces are still stored as one group.
        _ = try world.desk.undo()
        let group = try #require(try world.current().groups.first)
        #expect(group.mixed && group.person == nil && group.faces.count == 60)
        // Each keeps the faces their own name was given to, and nobody gets the other's.
        #expect(try world.photos(of: "Anna") == [1: 24])
        #expect(try world.photos(of: "Bob") == [9: 24])
        #expect(try world.desk.groups(unnamed: true).isEmpty)
        #expect(#expect(throws: PoolError.self) { try world.desk.name("g\(group.id)", as: "Casey") }?.message.contains("told apart") == true)
        // Grouping again reads what the person said now, and everyone has all their faces back.
        #expect(try People.regroup(store: world.store, record: world.people.load(), options: merging).groups == 2)
        #expect(try world.photos(of: "Anna") == [1: 30])
        #expect(try world.photos(of: "Bob") == [9: 30])
    }

    @Test func aPeopleFileThatContradictsItselfIsNotRead() throws {
        var record = PeopleRecord()
        _ = try record.apply(.name(faces: [anchor("a", x: 0.2)], name: "Anna", merge: false))
        _ = try record.apply(.name(faces: [anchor("b", x: 0.2)], name: "Bob", merge: false))
        #expect(record.inconsistency == nil)

        // Edited as a hand-edited file arrives: the record's JSON changed, then read back.
        func edited(_ edit: (inout [String: Any]) throws -> Void) throws -> PeopleRecord {
            var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
            try edit(&json)
            return try JSONDecoder().decode(PeopleRecord.self, from: JSONSerialization.data(withJSONObject: json))
        }
        func adding(_ kinds: [(id: Int, kind: PeopleDecision.Kind)], next: Int) -> (inout [String: Any]) throws -> Void {
            { json in
                let added = try kinds.map { ["id": $0.id, "date": 0, "kind": try JSONSerialization.jsonObject(with: JSONEncoder().encode($0.kind))] }
                json["decisions"] = (json["decisions"] as? [Any] ?? []) + added
                json["nextDecision"] = next
            }
        }

        // The next decision's number set back: a new decision would share an id, and one undo would take both back.
        let reused = try edited { $0["nextDecision"] = 1 }
        #expect(reused.inconsistency?.contains("next decision") == true)
        var twice = record
        twice.decisions.append(twice.decisions[0])
        #expect(twice.inconsistency?.contains("twice") == true)
        // Two merges that point at each other.
        let circle = try edited(adding([(3, .merge(from: "p1", into: "p2")), (4, .merge(from: "p2", into: "p1"))], next: 5))
        #expect(circle.inconsistency?.contains("circle") == true)
        let stranger = try edited(adding([(3, .reject(person: "p9", faces: [anchor("a", x: 0.2)]))], next: 4))
        #expect(stranger.inconsistency?.contains("p9") == true)

        // The file itself: read as it was written, refused once edited into a contradiction, and never repaired.
        let store = JSONPeopleStore(url: temporaryURL("people").appendingPathExtension("json"))
        try store.apply(.name(faces: [anchor("a", x: 0.2)], name: "Anna", merge: false))
        #expect(try store.load().people.map(\.name) == ["Anna"])
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        json["nextDecision"] = 1
        let edited = try JSONSerialization.data(withJSONObject: json)
        try edited.write(to: store.url)
        #expect { try store.load() } throws: { ($0 as? PeopleError).map(PoolError.init)?.code == "people.store_unreadable" }
        #expect(try Data(contentsOf: store.url) == edited)
    }

    @Test func twoWritersCannotBothNameOneGroup() throws {
        let interrupted = Mutex<InterruptedPeopleStore?>(nil)
        let world = try PeopleWorld { base in
            let store = InterruptedPeopleStore(base)
            interrupted.withLock { $0 = store }
            return store
        }
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.regroup()
        let group = try world.group(of: 1)
        let anchors = try world.current().exemplars(of: try #require(try world.current().groups.first).faces)
        // This command saw the group as unnamed; another names it Anna before this one saves.
        interrupted.withLock { $0?.beforeNextSave { base in _ = try? base.apply(.name(faces: anchors, name: "Anna", merge: false)) } }
        #expect { try world.desk.name(group, as: "Bob") } throws: { ($0 as? PoolError)?.message.contains("already Anna") == true }
        #expect(try world.desk.list().map(\.name) == ["Anna"])
        #expect(world.people.load().decisions.count == 1)
    }

    @Test func aNameTwoPeopleShareMeansTheOneSuggestedOrNeedsAnID() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.add(person: 3, count: 8, faces: &faces)
        try world.regroup()
        // Photos has two people called Alex; the second made-up person is the second of them.
        try namePhotos(world, [("AAAA-1111", "Alex", 1, 9), ("BBBB-2222", "Alex", 2, 8)])
        _ = try world.desk.name(try world.group(of: 2), as: "Alex")
        #expect(world.people.load().people.map(\.imported) == ["BBBB-2222"])
        // For a group Photos says nothing about, the name alone cannot say which Alex.
        #expect { try world.desk.name(try world.group(of: 3), as: "Alex", merge: true) } throws: { ($0 as? PoolError)?.message.contains("2 people are called Alex") == true }
        #expect { try world.desk.merge([try world.group(of: 3)], into: "Alex") } throws: { ($0 as? PoolError)?.message.contains("2 people are called Alex") == true }
        let other = try #require(try world.desk.list().first { $0.origin == "photos" })
        _ = try world.desk.merge([try world.group(of: 3)], into: other.id)
        #expect(world.people.load().people.map(\.imported).sorted { ($0 ?? "") < ($1 ?? "") } == ["AAAA-1111", "BBBB-2222"])
    }

    @Test func differentPeopleHoldsAgainstWhatPhotosSuggests() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.regroup()
        let group = try world.group(of: 1)
        try namePhotos(world, [("AAAA-1111", "Sam", 1, 9)])
        #expect(try world.desk.groups().map(\.person) == ["Sam"])
        // "This group is not who Photos says" can be said while the name is only a suggestion.
        _ = try world.desk.different(group, "Sam")
        #expect(try world.desk.groups().map(\.person) == [nil])
        #expect(try world.desk.groups(unnamed: true).map(\.faces) == [12])
        #expect(try #require(try world.current().person(matching: "Sam")).faces.isEmpty)
        // It holds when the names arrive again after it was said.
        try namePhotos(world, [("AAAA-1111", "Sam", 1, 12)])
        #expect(try world.desk.groups().map(\.person) == [nil])
    }

    @Test func aFewPhotosUnderANewRevisionDoNotShrinkEveryoneToThosePhotos() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        try world.regroup()
        func reread(_ photos: Range<Int>) throws {
            for index in photos {
                let row = try #require(try world.store.photoRows(ids: ["photo-1-\(index)"]).values.first)
                try world.store.saveFaces([(row, [FoundFace(
                    box: FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4), pixels: 200, quality: 0.6, roll: 0, yaw: 0, pitch: 0, sharpness: 300,
                    eyeOpenness: 0.25, vector: FaceVector(source: madeUpSource, revision: "2", confidence: 0.9, values: faces.face(of: 1)))])],
                    source: madeUpSource, revision: "2")
            }
        }
        // A pass over four photos under the model's new revision: the groups stay on the revision most faces still have.
        try reread(0..<4)
        let partial = try People.regroup(store: world.store, record: world.people.load(), source: madeUpSource, revision: "2")
        #expect(try world.store.groupingSource()?.revision == "1")
        #expect(partial.grouped == 18)
        // Readers use the pair the groups were made from, whatever has the most vectors.
        #expect(try world.current().groups.map(\.faces.count) == [10, 8])
        // Once the new revision has as many vectors as the old one has left, it takes over.
        try reread(4..<12)
        try People.regroup(store: world.store, record: world.people.load(), source: madeUpSource, revision: "2")
        #expect(try world.store.groupingSource()?.revision == "2")
        #expect(try world.current().groups.map(\.faces.count) == [12])
    }

    @Test func aModelIsPutInPlaceWholeOrNotAtAll() throws {
        let root = temporaryURL("face-models")
        let installed = root.appending(path: "sface"), staging = root.appending(path: "sface.partial-1")
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: installed.appending(path: "model"))
        try Data("new".utf8).write(to: staging.appending(path: "model"))
        try FaceModel.publish(staging, to: installed)
        #expect(try Data(contentsOf: installed.appending(path: "model")) == Data("new".utf8))
        #expect(FileManager.default.fileExists(atPath: installed.appending(path: ".complete").path))
        // An attempt whose folder is gone (another install removed it, as two sharing one folder did) leaves the model alone.
        #expect(throws: PoolError.self) { try FaceModel.publish(root.appending(path: "sface.partial-2"), to: installed) }
        #expect(try Data(contentsOf: installed.appending(path: "model")) == Data("new".utf8))
        #expect(FileManager.default.fileExists(atPath: installed.appending(path: ".complete").path))
    }

    @Test func theFaceModelMarkIsWrittenFoundAndRecognisedByUninstall() throws {
        let data = temporaryURL("face-data"), model = try #require(FaceModel.catalog.first)
        defer { try? FileManager.default.removeItem(at: data) }
        let root = data.appending(path: FaceModel.folderName), installed = model.directory(in: data)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = ModelFolder.attempt(for: model.id, in: root)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data("model".utf8).write(to: staging.appending(path: FaceModel.compiledModelName))
        #expect(!model.isInstalled(in: data))
        try FaceModel.publish(staging, to: installed)
        #expect(model.isInstalled(in: data))
        #expect(FileManager.default.fileExists(atPath: installed.appending(path: FaceModel.completeMark).path))
        guard case .folder(let entries)? = PoolData.owned(FaceModel.folderName, root) else { Issue.record("FaceModels is not pool's"); return }
        guard case .tree? = entries(model.id, installed) else { Issue.record("an installed model is not pool's"); return }
        // A manifest alone may be the person's own export, and a file with the mark's name is no folder.
        let export = root.appending(path: "my-face")
        try FileManager.default.createDirectory(at: export, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: export.appending(path: "pool-face-model.json"))
        #expect(entries("my-face", export) == nil)
        let file = root.appending(path: "loose")
        try Data().write(to: file)
        #expect(entries("loose", file) == nil)
    }

    @Test func theHostsPeopleFileIsInTheDataFolder() throws {
        let config = PoolConfig.standard(directory: PoolData.directory)
        let file = try #require((config.people as? JSONPeopleStore)?.url)
        #expect(file == JSONPeopleStore.defaultURL)
        #expect(file == PoolData.directory.appending(path: "people.json"))
    }

    @Test func anIgnoredGroupStaysIgnoredWhenAModelSplitsItInTwo() throws {
        let found = (1...24).map { face(Int64($0), photo: "p\($0)", x: 0.3, row: Int64($0)) }
        var record = PeopleRecord()
        _ = try record.apply(.ignore(faces: found.map(\.anchor)))
        let whole = People(evidence: .init(faces: found, groups: Dictionary(uniqueKeysWithValues: found.map { ($0.id, 1) })), record: record)
        #expect(whole.groups.map(\.ignored) == [true])
        // Split down the middle: neither half holds most of the ignored faces, both are made only of them.
        let halves = People(evidence: .init(faces: found, groups: Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0.id <= 12 ? 1 : 2) })), record: record)
        #expect(halves.groups.map(\.ignored) == [true, true])
        #expect(Set(halves.ignoredBy.keys) == [1, 2])
        // A group that only took a few of them in among other faces is not ignored for it.
        let others = (25...40).map { face(Int64($0), photo: "p\($0)", x: 0.3, row: Int64($0)) }
        var groups = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0.id <= 20 ? 1 : 2) })
        for other in others { groups[other.id] = 2 }
        #expect(People(evidence: .init(faces: found + others, groups: groups), record: record).groups.map(\.ignored) == [true, false])
    }

    @Test func nothingIsGroupedAgainWhenNothingItIsMadeFromChanged() throws {
        let world = try PeopleWorld()
        var faces = MadeUpFaces()
        try world.add(person: 1, count: 12, faces: &faces)
        try world.add(person: 2, count: 10, faces: &faces)
        #expect(try world.regroup().groups == 2)
        // The stored groups are emptied behind its back: a pass with nothing new does not make them again.
        try world.store.saveFaceGroups([:], state: [:])
        #expect(try world.regroup().grouped == 0)
        // Something the person says about who a face is, a new face or other settings each do.
        _ = try world.people.apply(.name(faces: [FaceAnchor(photo: "photo-1-0", box: FaceBox(x: 0.3, y: 0.3, width: 0.4, height: 0.4))], name: "Anna", merge: false))
        #expect(try world.regroup().grouped == 22)
        #expect(try world.regroup().grouped == 22)
        try world.add(person: 2, count: 1, from: 10, faces: &faces)
        #expect(try world.regroup().grouped == 23)
        try world.store.saveFaceGroups([:], state: [:])
        #expect(try People.regroup(store: world.store, record: world.people.load(), gate: FaceGate(minimumQuality: 0.05)).grouped == 23)
    }
}
