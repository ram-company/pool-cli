import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Synchronization
import Testing
@_spi(PoolCLI) import PoolModelsCoreML
@_spi(PoolCLI) import PoolIndexSQLite

@Suite(.hermetic) struct ModelAddTests {
    @Test(arguments: ["../x", "siglip2", "mine.partial", "mine.partial-1"])
    func anIdThatIsNotAPlainNameOrIsPoolsOwnIsRefusedBeforeAnythingRuns(id: String) async throws {
        let folder = temporaryURL("add")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("""
            {"id": "mine", "imageSize": 224, "batchSize": 8, "dimension": 512, "contextLength": 64,
             "padTokenID": 0, "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
            """.utf8).write(to: folder.appending(path: "pool-model.json"))
        let calls = Mutex(0)
        let error = await #expect(throws: PoolError.self) {
            try await SearchModel.add(folder: folder, id: id, freshQuery: { _, _ in
                calls.withLock { $0 += 1 }
                return 0
            }, progress: { _ in })
        }
        #expect(error?.code == "query.invalid_argument")
        #expect(calls.withLock { $0 } == 0)
    }
}

/// A model's files and its vectors in the index change together: an index that refuses the write
/// leaves both as they were, never new files over the old files' vectors.
@Suite(.hermetic) struct ModelSwapTests {
    let id = "swap-\(UUID().uuidString.prefix(8).lowercased())"
    let index = temporaryURL("swap").appending(path: "index.sqlite")

    /// A folder as an install leaves it, holding one file that says which install it is.
    func modelFolder(_ folder: URL, weights: String, complete: Bool, revision: Int = 1) throws {
        try FileManager.default.createDirectory(at: folder.appending(path: "text.mlmodelc"), withIntermediateDirectories: true)
        try Data("""
            {"id": "\(id)", "imageSize": 224, "batchSize": 8, "dimension": 2, "contextLength": 64, "revision": \(revision),
             "padTokenID": 0, "eosTokenID": 1, "attentionMask": false, "textPrefix": "", "crop": "center"}
            """.utf8).write(to: folder.appending(path: "pool-model.json"))
        try Data(weights.utf8).write(to: folder.appending(path: "weights"))
        try Data(weights.utf8).write(to: folder.appending(path: "text.mlmodelc/\(weights)-only"))
        if complete { try Data().write(to: folder.appending(path: ".complete")) }
    }

    /// Everything in the models folder that is this test's or no test's model.
    /// The models folder is shared by every suite in the process, so only this test's own names count.
    func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: SearchModel.root.path).filter { $0.hasPrefix(id) }.sorted()
    }

    func installed() throws -> (model: SearchModel, weights: String?) {
        let model = try SearchModel.named(id)
        let weights = try? String(contentsOf: model.directory.appending(path: "weights"), encoding: .utf8)
        return (model, model.isInstalled ? weights : nil)
    }

    /// Photo `x` gets a vector from the model with `signature`.
    func indexVector(signature: String) throws {
        let store = try PhotoStore(url: index, signature: signature)
        _ = try store.sync([record("x"), record("failed"), record("blank")], source: "a")
        let row = try #require(try store.rowIDs()["x"])
        try store.saveEmbeddings([(row, [1, 0])], failures: [])
    }

    /// `failed` failed with the model; `blank` has no pixels, which holds back every model.
    func indexFailures(signature: String) throws {
        let store = try PhotoStore(url: index, signature: signature)
        let rows = try store.rowIDs()
        try store.saveEmbeddings([], failures: [(try #require(rows["failed"]), "embedding failed")])
        try store.markUnavailable(try #require(rows["blank"]))
    }

    func vectors(signature: String) throws -> Int {
        try PhotoStore(url: index, signature: signature).vectorCount(signature: signature)
    }

    /// The database file goes read-only, so opening it for writing or writing to it fails as on a locked volume.
    func refusingWrites(_ body: () async throws -> Void) async throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: index.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: index.path) }
        try await body()
    }

    @Test func aReplacementTheIndexRefusesLeavesTheOldFilesAndTheirVectors() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true)
        let signature = try installed().model.signature
        try indexVector(signature: signature)
        let partial = ModelFolder.attempt(for: id, in: SearchModel.root)
        try modelFolder(partial, weights: "new", complete: false)

        try await refusingWrites {
            let error = await #expect(throws: PoolError.self) {
                try await SearchModel.publish(partial, as: id, droppingVectorsOf: [signature], index: index)
            }
            #expect(error?.code.hasPrefix("storage") == true, "\(String(describing: error))")
        }
        let weights = try installed().weights
        #expect(weights == "old")
        #expect(try vectors(signature: signature) == 1)
    }

    @Test func aRemovalTheIndexRefusesLeavesTheFilesAndTheirVectors() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true)
        let model = try installed().model
        try indexVector(signature: model.signature)

        try await refusingWrites {
            let error = await #expect(throws: PoolError.self) { try await model.uninstall(index: index) }
            #expect(error?.code.hasPrefix("storage") == true, "\(String(describing: error))")
        }
        let weights = try installed().weights
        #expect(weights == "old")
        #expect(try vectors(signature: model.signature) == 1)
    }

    @Test func aReplacementAndARemovalEndWithTheNewFilesAndNoOldVectorsOrFailures() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true)
        let signature = try installed().model.signature
        try indexVector(signature: signature)
        try indexFailures(signature: signature)
        let store = try PhotoStore(url: index, signature: signature)
        #expect(try store.progress().failed == 2)
        let partial = ModelFolder.attempt(for: id, in: SearchModel.root)
        try modelFolder(partial, weights: "new", complete: false)

        try await SearchModel.publish(partial, as: id, droppingVectorsOf: [signature], index: index)
        let weights = try installed().weights
        #expect(weights == "new")
        #expect(try vectors(signature: signature) == 0)
        // The new files try what the old ones failed on; a photo without pixels stays held back for every model.
        #expect(try store.progress().failed == 1)
        #expect(Set(try store.pendingEmbeddings(after: nil, limit: 10).map(\.record.id)) == ["x", "failed"])

        try indexVector(signature: signature)
        try await installed().model.uninstall(index: index)
        #expect(!FileManager.default.fileExists(atPath: SearchModel.root.appending(path: id).path))
        #expect(try vectors(signature: signature) == 0)
    }

    @Test func aSwapOverAnInstalledFolderLeavesOnlyTheNewFolderInTheModelsFolder() async throws {
        let directory = SearchModel.root.appending(path: id)
        try modelFolder(directory, weights: "old", complete: true)
        let partial = ModelFolder.attempt(for: id, in: SearchModel.root)
        try modelFolder(partial, weights: "new", complete: false)

        try await SearchModel.publish(partial, as: id, droppingVectorsOf: [], index: index)
        let weights = try installed().weights
        #expect(weights == "new")
        let nested = try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "text.mlmodelc").path)
        #expect(nested == ["new-only"])
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: ".complete").path))
        #expect(try leftovers() == [id])
    }

    @Test func twoAttemptsForOneIdStageApartAndTheLastToPublishWinsWithItsOwnFiles() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true)
        let first = ModelFolder.attempt(for: id, in: SearchModel.root)
        let second = ModelFolder.attempt(for: id, in: SearchModel.root)
        #expect(first != second)
        try modelFolder(first, weights: "first", complete: false)
        try modelFolder(second, weights: "second", complete: false)
        #expect(try String(contentsOf: first.appending(path: "weights"), encoding: .utf8) == "first")

        try await SearchModel.publish(first, as: id, droppingVectorsOf: [], index: index)
        #expect(try String(contentsOf: second.appending(path: "weights"), encoding: .utf8) == "second")
        try await SearchModel.publish(second, as: id, droppingVectorsOf: [], index: index)
        let weights = try installed().weights
        #expect(weights == "second")
        let nested = try FileManager.default.contentsOfDirectory(atPath: SearchModel.root.appending(path: "\(id)/text.mlmodelc").path)
        #expect(nested == ["second-only"])
        #expect(try leftovers() == [id])
    }

    @Test func aReplacementDropsTheNewAndTheInstalledRevisionsVectorsAndNoOtherModels() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true, revision: 1)
        let installedSignature = try installed().model.signature
        let incoming = temporaryURL("incoming")
        try modelFolder(incoming, weights: "new", complete: false, revision: 2)
        let signatures = try ConvertedModel.Addition(folder: incoming, id: nil).replacedSignatures(in: PoolData.directory)
        let newSignature = "\(id)|coreml|r2"
        #expect(signatures == [installedSignature, newSignature].sorted())
        for signature in signatures + ["other|coreml|r1"] { try indexVector(signature: signature) }

        let partial = ModelFolder.attempt(for: id, in: SearchModel.root)
        try FileManager.default.copyItem(at: incoming, to: partial)
        try await SearchModel.publish(partial, as: id, droppingVectorsOf: signatures, index: index)
        #expect(try vectors(signature: installedSignature) == 0)
        #expect(try vectors(signature: newSignature) == 0)
        #expect(try vectors(signature: "other|coreml|r1") == 1)
        #expect(try installed().model.signature == newSignature)
    }

    @Test func aRunningIndexPassHoldsBackTheDeleteAndTheFiles() async throws {
        try modelFolder(SearchModel.root.appending(path: id), weights: "old", complete: true)
        let model = try installed().model
        try indexVector(signature: model.signature)
        let partial = ModelFolder.attempt(for: id, in: SearchModel.root)
        try modelFolder(partial, weights: "new", complete: false)
        let pass = try IndexLock(for: index)
        let waitedOn = Mutex<[Int32]>([])
        // Stops at the first wait, so the test shows what a waiting command has not touched yet.
        let stop: (Int32) -> Void = { pid in
            waitedOn.withLock { $0.append(pid) }
            withUnsafeCurrentTask { $0?.cancel() }
        }

        let replacing = await #expect(throws: PoolError.self) {
            try await SearchModel.publish(partial, as: id, droppingVectorsOf: [model.signature], index: index, onWait: stop)
        }
        let removing = await #expect(throws: PoolError.self) { try await model.uninstall(index: index, onWait: stop) }
        withExtendedLifetime(pass) { }
        #expect(replacing?.code == "cancelled" && removing?.code == "cancelled")
        #expect(waitedOn.withLock { $0 } == [getpid(), getpid()])
        let weights = try installed().weights
        #expect(weights == "old")
        #expect(try vectors(signature: model.signature) == 1)
    }
}
