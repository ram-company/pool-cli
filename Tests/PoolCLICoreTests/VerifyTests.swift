import CoreGraphics
import Foundation
import Synchronization
@_spi(PoolCLI) @testable import PoolCLICore
import Testing
@_spi(PoolCLI) import PoolSearch
@_spi(PoolCLI) import PoolIndexSQLite

/// Clef's answer giving "shows it" this probability, in Workers AI's wrapping.
private func clefAnswer(_ probability: Double) -> [String: Any] {
    ["result": ["answers": ["match": ["type": "score", "probabilities": ["0": 1 - probability, "1": probability, "2": 0]]]], "success": true]
}

@Suite(.hermetic) struct VerifyTests {
    @Test func everyProviderShapeGivesTheSameAnswers() throws {
        let ollama = #"{"answers":{"match":{"type":"score","probabilities":{"0":0.25,"1":0.5,"2":0.25}},"label":{"type":"choice","choice":"food","probabilities":{"food":0.9,"pet":0.1}}},"usage":{"input_tokens":429}}"#
        let object = try #require(JSONSerialization.jsonObject(with: Data(ollama.utf8)) as? [String: Any])
        let reply = try #require(DecisionClient.reply(in: object))
        #expect(reply.answers["match"]?.probabilities["0"] == 0.25)
        #expect(reply.answers["label"]?.choice == "food")
        #expect(reply.inputTokens == 429)
        #expect(DecisionClient.reply(in: clefAnswer(0.25))?.answers["match"]?.probabilities["0"] == 0.75)
        #expect(DecisionClient.reply(in: ["errors": [String]()]) == nil)
    }

    @Test func eachProviderGetsThePhotoItsOwnWay() throws {
        let workers = Provider(id: "cloudflare", kind: .workersAI, baseURL: URL(string: "https://api.cloudflare.com/client/v4")!, auth: .none, accountID: "abc", environment: [])
        let (url, _, body) = try DecisionClient(provider: workers, model: "@cf/cloudflare/clef").request(state: "s", jpeg: Data([1]), questions: [:])
        #expect(url.absoluteString == "https://api.cloudflare.com/client/v4/accounts/abc/ai/run/@cf/cloudflare/clef")
        #expect((body["images"] as? [String]) == ["data:image/jpeg;base64,AQ=="] && body["model"] == nil)

        let jev = Provider(id: "jev", kind: .jev, baseURL: URL(string: "https://api.typesafe.ai/v1")!, auth: .none, environment: [])
        let (jevURL, headers, jevBody) = try DecisionClient(provider: jev, model: "jev-latest").request(state: "s", jpeg: Data([1]), questions: [:])
        #expect(jevURL.absoluteString == "https://api.typesafe.ai/v1/systemone")
        #expect(headers["TypeSafe-Danger-Zone-Images"] == "true")
        #expect((jevBody["state"] as? [String: String])?["photo"] == "photo-asset")
        #expect(((jevBody["assets"] as? [String: Any])?["photo-asset"] as? [String: String])?["data_base64"] == "AQ==")
    }

    @Test func aNarrowPhotoIsScaledAndPaddedIntoEveryProvidersLimits() throws {
        let tall = DecisionClient.fitted(try blankImage(width: 236, height: 512))
        #expect(tall.width == 300 && tall.height == 651)
        let strip = DecisionClient.fitted(try blankImage(width: 2000, height: 200))
        #expect(strip.width == 1568 && strip.height == 300)
        #expect(DecisionClient.fitted(try blankImage(width: 640, height: 480)).width == 640)
    }

    /// A folder of photos in an index, for areas whose picks are read and asked about.
    private func photos(_ names: [String]) async throws -> (store: PhotoStore, ids: [String]) {
        let root = temporaryURL("verify")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let jpeg = try #require(Images.jpegData(try blankImage(width: 64, height: 48), quality: 0.8))
        for name in names { try jpeg.write(to: root.appending(path: "\(name).jpg")) }
        let source = try FolderSource(root: root)
        let store = try PhotoStore(url: root.appending(path: "index.sqlite"), signature: "test")
        let records = try await source.assets()
        _ = try store.sync(records, source: source.id)
        return (store, records.map(\.id).sorted())
    }

    private func area(_ feature: Int, _ ids: [String]) -> AreaResult {
        AreaResult(feature: feature, name: "spot", count: ids.count, matches: ids.map {
            AreaHit(id: $0, kind: "photo", date: nil, score: 0.1, moment: nil, meters: 0, verified: nil, latitude: 0, longitude: 0)
        })
    }

    private func verifier(host: String) -> ClefVerifier {
        let provider = Provider(id: "test", kind: .ollama, baseURL: URL(string: "https://\(host)")!, auth: .bearer, environment: ["POOL_TEST_CLEF_KEY"])
        return ClefVerifier(client: DecisionClient(provider: provider, model: "clef-flash"))
    }

    @Test func aRejectedPickMakesRoomForTheNextCandidate() async throws {
        let (store, ids) = try await photos(["a", "b", "c"])
        let answers = [0.1, 0.9, 0.7]
        HTTPStub.answer(host: "clef.test") { index, _ in .init(clefAnswer(answers[index])) }
        let verified = try await AreaSearch.verify([area(0, ids)], text: "a dog", perArea: 1, store: store, verifier: verifier(host: "clef.test"))

        #expect(verified[0].matches.map(\.id) == [ids[1]])
        #expect(verified[0].matches[0].verified == 0.9)
        let headers = HTTPStub.headers(host: "clef.test")
        #expect(headers.count == 2)
        #expect(headers.first?["Authorization"] == "Bearer secret")
    }

    /// Areas are asked about side by side; the answer keeps the order they came in, and progress counts each once.
    @Test func manyAreasKeepTheirOrderAndAskOncePerPick() async throws {
        let (store, ids) = try await photos(["a", "b"])
        HTTPStub.answer(host: "areas.test") { _, _ in .init(clefAnswer(0.9)) }
        let done = Mutex([Int]())
        let areas = (0..<10).map { area($0, $0 == 3 ? [] : ids) }
        let verified = try await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "areas.test")) { count, _ in
            done.withLock { $0.append(count) }
        }

        #expect(verified.map(\.feature) == Array(0..<10))
        #expect(verified.map(\.matches.count) == (0..<10).map { $0 == 3 ? 0 : 1 })
        #expect(HTTPStub.bodies(host: "areas.test").count == 9)
        #expect(done.withLock { $0 } == Array(1...10))
    }

    @Test func aRefusedPhotoFailsTheAreasAndStopsAsking() async throws {
        let (store, ids) = try await photos(["a"])
        HTTPStub.answer(host: "refused.test") { _, _ in .init(status: 401, [:]) }
        let areas = (0..<40).map { area($0, ids) }
        let error = await #expect(throws: PoolError.self) {
            try await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "refused.test"))
        }
        #expect(error?.code == "model.key_rejected")
        #expect(HTTPStub.bodies(host: "refused.test").count <= AreaSearch.remoteAreasAtOnce)
    }

    @Test(.timeLimit(.minutes(1))) func aStopWhileAskingIsCancelled() async throws {
        let (store, ids) = try await photos(["a"])
        HTTPStub.answer(host: "busy.test") { _, _ in .init(status: 429, headers: ["Retry-After": "60"], [:]) }
        let areas = (0..<10).map { area($0, ids) }
        let asking = Task { try await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "busy.test")) }
        while HTTPStub.bodies(host: "busy.test").count < AreaSearch.remoteAreasAtOnce { try await Task.sleep(for: .milliseconds(5)) }
        asking.cancel()
        await #expect(throws: PoolError.cancelled) { try await asking.value }
    }
}
