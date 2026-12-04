import CoreGraphics
import Foundation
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

    @Test func aRejectedPickMakesRoomForTheNextCandidate() async throws {
        let root = temporaryURL("verify")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let jpeg = try #require(Images.jpegData(try blankImage(width: 64, height: 48), quality: 0.8))
        for name in ["a", "b", "c"] { try jpeg.write(to: root.appending(path: "\(name).jpg")) }
        let source = try FolderSource(root: root)
        let store = try PhotoStore(url: root.appending(path: "index.sqlite"), signature: "test")
        let records = try await source.assets()
        _ = try store.sync(records, source: source.id)
        let ids = records.map(\.id).sorted()
        let hits = ids.map { AreaHit(id: $0, kind: "photo", date: nil, score: 0.1, moment: nil, meters: 0, verified: nil, latitude: 0, longitude: 0) }
        let result = AreaResult(feature: 0, name: "spot", count: 3, matches: hits)

        let answers = [0.1, 0.9, 0.7]
        HTTPStub.answer(host: "clef.test") { index, _ in .init(clefAnswer(answers[index])) }
        let provider = Provider(id: "test", kind: .ollama, baseURL: URL(string: "https://clef.test")!, auth: .bearer, environment: ["POOL_TEST_CLEF_KEY"])
        let verifier = ClefVerifier(client: DecisionClient(provider: provider, model: "clef-flash"))
        let verified = try await AreaSearch.verify([result], text: "a dog", perArea: 1, store: store, verifier: verifier)

        #expect(verified[0].matches.map(\.id) == [ids[1]])
        #expect(verified[0].matches[0].verified == 0.9)
        let headers = HTTPStub.headers(host: "clef.test")
        #expect(headers.count == 2)
        #expect(headers.first?["Authorization"] == "Bearer secret")
    }
}
