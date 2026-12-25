import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
@_spi(PoolCLI) import PoolFaces

@Suite(.hermetic) struct FaceTests {
    @Test func aFaceModelIsNamedInAnyCase() {
        let internals = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: .standard(directory: temporaryURL("faces")))
        #expect(internals.faceSource(forModel: "Apple") == FaceEmbedders.appleSourceID)
        #expect(internals.faceSource(forModel: "SFace") == "sface")
    }

    @Test func scoresCountPairsAndFacesAgainstKnownPeople() {
        // Anna's four faces: three in group 1, one alone. Bob's two: one in group 1, one in group 2.
        let truth: [Int64: String] = [1: "anna", 2: "anna", 3: "anna", 4: "anna", 5: "bob", 6: "bob"]
        let scores = PeopleScore.score(truth: truth, groups: [1: 1, 2: 1, 3: 1, 5: 1, 6: 2])
        #expect(scores.labelled == 6)
        #expect(scores.people == 2)
        // Group 1 has six pairs, three of them Anna with Anna; Anna has six pairs and Bob one.
        #expect(scores.pairPrecision == 0.5)
        #expect(scores.pairRecall == 0.4286)
        #expect(scores.grouped == 0.8333)
        #expect(scores.bCubedPrecision == 0.75)
        #expect(scores.bCubedRecall == 0.5833)
        #expect(scores.groupsPerPersonMost == 2)
    }

    /// Photos counts a face's centre from the bottom left of the upright photo; pool's boxes count from the top left.
    @Test func aFaceCentreFromPhotosIsCountedFromTheTopLikeAFaceBox() {
        let centre = NamedFace(person: "a", name: "A", isOwner: false, photo: "p", x: 0.2, y: 0.75).uprightCentre
        #expect(centre.x == 0.2 && centre.y == 0.25)
        // A face in the upper left of the photo, as Photos and as pool describe it.
        let face = FaceRecord(id: 1, photoRow: 1, photo: "p", box: FaceBox(x: 0.1, y: 0.15, width: 0.2, height: 0.2), pixels: 200)
        #expect(People.match(NamedFace(person: "a", name: "A", isOwner: false, photo: "p", x: 0.2, y: 0.75), among: [face])?.id == 1)
        #expect(People.match(NamedFace(person: "a", name: "A", isOwner: false, photo: "p", x: 0.2, y: 0.25), among: [face]) == nil)
    }

    @Test func theGateDecidesFromStoredNumbersAndClosedEyesComeLast() {
        var face = FaceRecord(
            id: 1, photoRow: 1, photo: "a", box: FaceBox(x: 0, y: 0, width: 0.2, height: 0.2), pixels: 200, quality: 0.6, roll: 0, yaw: 0, pitch: 0,
            sharpness: 300, eyeOpenness: 0.25, confidence: 0.9, hasVector: true)
        let gate = FaceGate()
        #expect(gate.admits(face))
        var small = face
        small.pixels = 40
        #expect(!gate.admits(small))
        var unsure = face
        unsure.confidence = 0.1
        #expect(!gate.admits(unsure))
        var turned = face
        turned.yaw = 1.2
        #expect(!gate.admits(turned))
        #expect(turned.eyesOpen == nil)
        let open = face.shotScore
        face.eyeOpenness = 0.05
        #expect(face.eyesOpen == false)
        #expect(face.shotScore < open / 2)
    }
    /// An open model that cannot load reaches scripts and agents as `model.load_failed`.
    @Test func anOpenModelThatCannotLoadReportsWhatItDidBefore() throws {
        let folder = temporaryURL("face-model")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(#"{"inputs": [], "embeddings": []}"#.utf8).write(to: folder.appending(path: "parity.json"))
        func failure() -> PoolError? {
            do throws(PoolError) { _ = try FaceModel.selfCheck(folder) } catch { return error }
            return nil
        }
        let missing = try #require(failure())
        #expect(missing.code == "model.load_failed")
        guard case .model(.loadFailed(let reason)) = missing else { Issue.record("\(missing)"); return }
        #expect(reason.hasPrefix("pool-face-model.json: "))
        // A whole manifest beside no model: the model itself fails to load.
        try Data(#"{"id": "sface", "inputSize": 112, "dimension": 128}"#.utf8).write(to: folder.appending(path: "pool-face-model.json"))
        let unloadable = try #require(failure())
        #expect(unloadable.code == "model.load_failed")
        #expect(unloadable.exitCode == 1)
        #expect(unloadable.next.map(\.command) == ["pool doctor"])
    }
}
