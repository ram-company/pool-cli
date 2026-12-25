import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import PoolSourcesTesting
import Synchronization
import Testing

/// A made-up face model speaking `pool-faces/1`; its first argument picks how it misbehaves.
private let madeUpProgram = #"""
import json, os, sys, time
mode, directory = sys.argv[1], None
def send(message): print(json.dumps(message), flush=True)
for line in sys.stdin:
    request = json.loads(line)
    rid, method = request["id"], request["method"]
    if method == "hello":
        directory = request["directory"]
        if mode == "garbage":
            print("loading weights...", flush=True)
            continue
        send({"id": rid, "result": {
            "protocol": "pool-faces/2" if mode == "future" else "pool-faces/1", "name": "Made-up faces", "summary": "For tests.",
            "license": "Made-up licence", "licenseURL": "https://example.com/licence", "revision": "r7",
            "grouper": None if mode == "nogroup" else "one-group", "installed": mode != "uninstalled", "concurrency": 2,
            "folderMadeByPool": os.path.isdir(directory)}})
    elif method == "read":
        if mode == "exit":
            print("out of memory", file=sys.stderr, flush=True)
            sys.exit(3)
        if mode == "unended":
            sys.stderr.write("no model")
            sys.exit(3)
        if mode == "slow":
            time.sleep(30)
        if not os.path.isfile(request["image"]):
            send({"id": rid, "error": {"message": "there is no picture"}})
            continue
        send({"id": rid, "result": {"faces": [
            {"box": {"x": 0.25, "y": 0.25, "width": 0.5, "height": 0.5}, "confidence": 0.9, "yaw": 3.0, "vector": [0.6, 0.8]},
            {"box": {"x": 0.9, "y": 0.9, "width": 0.5, "height": 0.5}, "confidence": 0.9}]}})
    elif method == "group":
        with open(os.path.join(directory, "said.json"), "w") as said:
            json.dump(request["said"], said)
        if mode == "slow":
            time.sleep(30)
        if mode == "refuse":
            send({"id": rid, "error": {"message": "too few faces"}})
            continue
        ids = [face["id"] for face in request["faces"]]
        send({"id": rid, "result": {"groups": [ids + [999]] if mode == "stranger" else [ids]}})
    elif method == "install":
        send({"id": rid, "progress": 0.5})
        while mode == "slow":
            time.sleep(0.05)
            send({"id": rid, "progress": 0.5})
        open(os.path.join(directory, "weights"), "w").close()
        send({"id": rid, "result": {}})
    elif method == "remove":
        os.remove(os.path.join(directory, "weights"))
        send({"id": rid, "result": {}})
"""#

@Suite(.hermetic) struct FaceConnectorTests {
    private let data = temporaryURL("connector-data")

    private func connector(_ mode: String, id: String = "madeup") throws -> FaceConnector {
        let script = temporaryURL("connector").appendingPathExtension("py")
        try Data(madeUpProgram.utf8).write(to: script)
        var connector = FaceConnector(.init(id: id, command: "/usr/bin/python3", arguments: ["-I", script.path, mode]), dataDirectory: data)
        connector.timeouts.read = .milliseconds(500)
        connector.timeouts.exit = .milliseconds(200)
        return connector
    }

    @Test func aProgramThatIsNotThereIsMissingAndTheSettingsAreWhereToLook() {
        let connector = FaceConnector(.init(id: "gone", command: "/nonexistent/pool-faces-gone"), dataDirectory: data)
        let error = #expect(throws: PoolError.self) { try connector.start() }
        #expect(error?.code == "people.connector_missing")
        #expect(error?.next.map(\.command) == ["pool config show"])
    }

    @Test(arguments: [("future", "speaks pool-faces/2"), ("garbage", "not pool-faces/1: 'loading weights...'")])
    func aProgramThatSpeaksSomethingElseFailsAtItsHello(mode: String, says: String) throws {
        let error = #expect(throws: PoolError.self) { try connector(mode).start() }
        #expect(error?.code == "people.connector_failed")
        #expect(error?.message.contains(says) == true)
        #expect(error?.isRetrySafe == false)
    }

    @Test func picturesGoOverAsFilesThatLastOnlyUntilTheirAnswer() async throws {
        let session = try connector("ok").start()
        defer { session.close() }
        #expect(session.hello.name == "Made-up faces" && session.hello.revision == "r7")
        let reader = session.reader
        #expect(reader.source == "madeup" && reader.revision == "r7+\(session.connector.launch)")
        let faces = try await reader.faces(in: blankImage(width: 40, height: 20))
        // The face outside the picture is dropped; the one inside keeps its measures and its vector, under the settings id.
        #expect(faces.count == 1)
        #expect(faces.first?.pixels == 10 && faces.first?.yaw == 3)
        #expect(faces.first?.vector?.source == "madeup" && faces.first?.vector?.revision == reader.revision)
        #expect(try FileManager.default.contentsOfDirectory(atPath: session.pictures.path).isEmpty)
        session.close()
        #expect(!FileManager.default.fileExists(atPath: session.pictures.path))
    }

    @Test func aProgramThatExitsMidPassFailsWithItsLastWordsAndStopsWhatWaits() async throws {
        let session = try connector("exit").start()
        defer { session.close() }
        let heard = Mutex<PoolError?>(nil)
        session.onFailure { error in heard.withLock { $0 = error } }
        await #expect(throws: FaceModelError.self) { try await session.reader.faces(in: blankImage()) }
        let failure = try #require(session.failure)
        #expect(failure.code == "people.connector_failed")
        #expect(failure.message.contains("exited with status 3") && failure.message.contains("'out of memory'"))
        #expect(heard.withLock { $0 } == failure)
        // Nothing more is asked of a program that failed.
        await #expect(throws: FaceModelError.self) { try await session.reader.faces(in: blankImage()) }
    }

    @Test func lastWordsWithoutANewlineAreHeardToo() async throws {
        let session = try connector("unended").start()
        defer { session.close() }
        await #expect(throws: FaceModelError.self) { try await session.reader.faces(in: blankImage()) }
        #expect(session.failure?.message.contains("'no model'") == true)
    }

    @Test func aProgramThatDoesNotAnswerInTimeIsEndedAndMayBeTriedAgain() async throws {
        let session = try connector("slow").start()
        defer { session.close() }
        await #expect(throws: FaceModelError.self) { try await session.reader.faces(in: blankImage()) }
        let failure = try #require(session.failure)
        #expect(failure.code == "people.connector_timed_out")
        #expect(failure.isRetrySafe)
    }

    @Test func aProgramThatIsNotInstalledReadsNothingAndSaysToInstallIt() throws {
        let error = #expect(throws: PoolError.self) {
            try FaceEmbedding(model: "madeup", embedders: FaceEmbedders(appleEmbedder: { nil }), connectors: [connector("uninstalled")]) { nil }
        }
        #expect(error == .people(.faceModelNotInstalled("madeup")))
    }

    @Test func aPassReadsWithTheSessionCheckedBeforeTheLockAndTheNextStartsItAgain() async throws {
        let ok = try connector("ok")
        let embedding = try FaceEmbedding(model: "MadeUp", embedders: FaceEmbedders(appleEmbedder: { nil }), connectors: [ok]) { nil }
        let first = try embedding.pass(connectors: [ok])
        #expect(first.source == "madeup" && first.revision == "r7+\(ok.launch)")
        first.end()
        let second = try embedding.pass(connectors: [ok])
        defer { second.end() }
        #expect(second.session !== first.session)
        #expect(try await second.reader.faces(in: blankImage()).count == 1)
    }

    @Test func aPassFollowsTheSettingsAsTheyAreWhenItStarts() throws {
        let ok = try connector("ok")
        let embedding = try FaceEmbedding(model: "madeup", embedders: FaceEmbedders(appleEmbedder: { nil }), connectors: [ok]) { nil }
        let changed = try connector("nogroup")
        let pass = try embedding.pass(connectors: [changed])
        defer { pass.end() }
        #expect(pass.session?.connector.arguments == changed.arguments && pass.session?.grouper == nil)
        // Another program under the same id and revision is another model: it reads every photo again.
        #expect(pass.revision != "r7+\(ok.launch)" && ok.launch != changed.launch)
        let error = #expect(throws: PoolError.self) { try embedding.pass(connectors: []) }
        #expect(error?.code == "config.invalid")
    }

    @Test func aPassStopsAtOnceWhenTheProgramFailsAndKeepsWhatItRead() async throws {
        let store = try PhotoStore(url: temporaryURL("connector-index"), signature: "test")
        let photos = (0..<40).map { record("p\($0)", source: "memory") }
        _ = try store.sync(photos, source: "memory")
        let source = InMemoryAssetSource(records: photos, images: Dictionary(uniqueKeysWithValues: try photos.map { ($0.id, try blankImage(width: 10, height: 10)) }))
        let indexer = Indexer(store: store, embedding: EmbeddingService(model: .siglip2))
        let exits = try connector("exit")
        let embedding = try FaceEmbedding(model: "madeup", embedders: FaceEmbedders(appleEmbedder: { nil }), connectors: [exits]) { nil }
        let pass = try embedding.pass(connectors: [exits])
        defer { pass.end() }
        let error = await #expect(throws: PoolError.self) { try await indexer.readFaces(source: source, query: PhotoQuery(), pass: pass) }
        #expect(error?.code == "people.connector_failed")
    }

    @Test func groupsComeFromTheProgramWithLabelsNoOneOutsideCanRead() throws {
        let session = try connector("ok").start()
        defer { session.close() }
        let grouper = try #require(session.grouper)
        #expect(grouper.signature.contains("one-group"))
        let faces = FacesToGroup(faces: [
            FaceRecord(id: 7, photoRow: 1, photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 100),
            FaceRecord(id: 3, photoRow: 2, photo: "b", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 100),
        ], dimension: 2, vectors: [1, 0, 0, 1])
        let said = FaceLabels(labels: [7: ["person:Anna"]], people: ["person:Anna"], different: [["person:Anna", "person:Boris"]])
        #expect(try grouper.groups(of: faces, respecting: said) == [[3, 7]])
        let sent = try String(contentsOf: session.connector.directory.appending(path: "said.json"), encoding: .utf8)
        #expect(!sent.contains("Anna") && !sent.contains("Boris") && !sent.contains("person"))
        let opaque = ConnectorGrouper.opaque(said)
        #expect(opaque.labels == ["7": ["l1"]] && opaque.people == ["l1"] && opaque.different == [["l1", "l2"]])
    }

    @Test func groupsNamingAFacePoolNeverSentFailTheProgram() throws {
        let session = try connector("stranger").start()
        defer { session.close() }
        let faces = FacesToGroup(faces: [FaceRecord(id: 1, photoRow: 1, photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 100)], dimension: 1, vectors: [1])
        #expect(throws: FaceModelError.self) { try session.grouper?.groups(of: faces, respecting: FaceLabels()) }
        #expect(session.failure?.code == "people.connector_failed")
    }

    @Test func aRefusedGroupKeepsTheProgramsOwnReason() throws {
        let session = try connector("refuse").start()
        defer { session.close() }
        #expect(throws: FaceModelError.self) { try session.grouper?.groups(of: twoFaces, respecting: FaceLabels()) }
        #expect(session.failure == .people(.connectorFailed("madeup", reason: "it refused group: too few faces")))
    }

    @Test func aCancelledInstallOrGroupEndsTheProgramAsCancelled() async throws {
        let installing = try connector("slow").start()
        let install = Task { () async throws(any Error) in try await installing.install { _ in } }
        try await Task.sleep(for: .milliseconds(300))
        install.cancel()
        await #expect(throws: PoolError.cancelled) { try await install.value }

        let grouping = try connector("slow").start()
        let grouper = try #require(grouping.grouper)
        let group = Task { try grouper.groups(of: twoFaces, respecting: FaceLabels()) }
        try await Task.sleep(for: .milliseconds(300))
        group.cancel()
        await #expect(throws: FaceModelError.self) { try await group.value }
        #expect(grouping.failure == .cancelled)
    }

    private var twoFaces: FacesToGroup {
        FacesToGroup(faces: [
            FaceRecord(id: 1, photoRow: 1, photo: "a", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 100),
            FaceRecord(id: 2, photoRow: 2, photo: "b", box: FaceBox(x: 0.1, y: 0.1, width: 0.2, height: 0.2), pixels: 100),
        ], dimension: 2, vectors: [1, 0, 1, 0])
    }

    @Test func installAndRemoveAreTheProgramsOwnInTheFolderPoolMadeForIt() async throws {
        let session = try connector("ok").start()
        defer { session.close() }
        let reported = Mutex([Double]())
        try await session.install { progress in reported.withLock { $0.append(progress) } }
        #expect(reported.withLock { $0 } == [0.5])
        let weights = session.connector.directory.appending(path: "weights")
        #expect(FileManager.default.fileExists(atPath: weights.path))
        try await session.remove()
        #expect(!FileManager.default.fileExists(atPath: weights.path))
        let mode = try FileManager.default.attributesOfItem(atPath: session.connector.directory.path)[.posixPermissions] as? Int
        #expect(mode == 0o700)
    }

    @Test func theSettingsNameTheConnectorsTheirVectorsAreTheirOwnSourceAndOnlyTheirLaunchGroupsThem() throws {
        // The only test that writes the settings file, which every suite of this process shares.
        let ok = try connector("ok")
        var settings = PoolSettings()
        settings.faceModels = [.init(id: "madeup", command: ok.command.path, arguments: ok.arguments)]
        try settings.save()
        let host = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: PoolConfig.standard(directory: data))
        #expect(try host.faceConnectors().map(\.id) == ["madeup"])
        #expect(try FaceEmbedders.sources().contains("madeup"))
        #expect(host.faceSource(forModel: "MadeUp") == "madeup")
        #expect(host.faceSource(forModel: FaceEmbedders.apple) == FaceEmbedders.appleSourceID)
        #expect(host.readFacesNext(openModelInstalled: false, connectors: [("madeup", true)]).map(\.command) == ["pool index --people --face-model madeup"])
        #expect(host.readFacesNext(openModelInstalled: true, connectors: [("madeup", true)]).map(\.command) == ["pool index --people", "pool index --people --face-model madeup"])
        // One not installed is offered to install, with no licence accepted for the person.
        #expect(host.readFacesNext(openModelInstalled: false, connectors: [("madeup", false)]).map(\.command) == ["pool people models install madeup", "pool people models install sface"])
        #expect(host.readFacesNext(openModelInstalled: true, connectors: [("madeup", false)]).map(\.command) == ["pool index --people"])
        // Started for a grouping alone, a program groups only the vectors its own launch made.
        let configured = try #require(try host.faceConnectors().first)
        #expect(try host.grouper(for: "madeup", revision: "r7+\(configured.launch)", pass: nil)?.signature.contains("one-group") == true)
        #expect(try host.grouper(for: "madeup", revision: "r7+0123456789ab", pass: nil) == nil)
        #expect(try host.grouper(for: "madeup", revision: "r6+\(configured.launch)", pass: nil) == nil)
    }

    @Test func facesAreGroupedByTheGrouperOfTheModelWhoseVectorsAreGrouped() throws {
        let host = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: PoolConfig.standard(directory: data))
        let ok = try connector("ok")
        let pass = try FaceEmbedding(model: "madeup", embedders: host.faces, connectors: [ok]) { nil }.pass(connectors: [ok])
        defer { pass.end() }
        #expect(try host.grouper(for: "madeup", revision: pass.revision, pass: pass)?.signature.contains("one-group") == true)
        #expect(try host.grouper(for: "sface", revision: "1", pass: pass)?.signature == PoolFaceGrouper.tuned(for: "sface").signature)
        let nogroup = try connector("nogroup")
        let ungrouped = try FaceEmbedding(model: "madeup", embedders: host.faces, connectors: [nogroup]) { nil }.pass(connectors: [nogroup])
        defer { ungrouped.end() }
        // pool groups a program's faces without its quality, which the program may leave out.
        let grouper = try #require(try host.grouper(for: "madeup", revision: ungrouped.revision, pass: ungrouped))
        for quality in [nil, -0.2] {
            let faces = FacesToGroup(faces: (1...6).map { id in
                FaceRecord(id: id, photoRow: id, photo: "p\(id)", box: FaceBox(x: 0.1, y: 0.1, width: 0.5, height: 0.5), pixels: 100, quality: quality, confidence: 0.9, hasVector: true)
            }, dimension: 2, vectors: (1...6).flatMap { _ in [Float(0.6), 0.8] })
            #expect(try grouper.groups(of: faces, respecting: FaceLabels()) == [Array(1...6)])
        }
    }

    @Test func vectorsAnotherLaunchMadeKeepTheirGroupsAndNeverGoToThePassProgram() throws {
        let host = HostInternals(photoLibrary: nil, appleFaceEmbedder: { nil }, config: PoolConfig.standard(directory: data))
        let ok = try connector("ok")
        let pass = try FaceEmbedding(model: "madeup", embedders: host.faces, connectors: [ok]) { nil }.pass(connectors: [ok])
        defer { pass.end() }
        #expect(try host.grouper(for: "madeup", revision: "r7+0123456789ab", pass: pass) == nil)
    }
}
