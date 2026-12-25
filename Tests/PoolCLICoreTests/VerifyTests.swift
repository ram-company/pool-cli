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

/// A clock whose sleepers wake at once, at the time they asked for.
private final class JumpingClock: Clock {
    struct Instant: InstantProtocol {
        var offset = Swift.Duration.zero
        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (left: Instant, right: Instant) -> Bool { left.offset < right.offset }
    }

    private let current = Mutex(Instant())
    var now: Instant { current.withLock { $0 } }
    let minimumResolution = Duration.zero

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
        current.withLock { $0 = max($0, deadline) }
    }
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
        let verified = await AreaSearch.verify([area(0, ids)], text: "a dog", perArea: 1, store: store, verifier: verifier(host: "clef.test")).finished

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
        let verified = await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "areas.test")) { count, _ in
            done.withLock { $0.append(count) }
        }.finished

        #expect(verified.map(\.feature) == Array(0..<10))
        #expect(verified.map(\.matches.count) == (0..<10).map { $0 == 3 ? 0 : 1 })
        #expect(HTTPStub.bodies(host: "areas.test").count == 9)
        #expect(done.withLock { $0 } == Array(1...10))
    }

    @Test func aRefusedPhotoFailsTheAreasAndStopsAsking() async throws {
        let (store, ids) = try await photos(["a"])
        HTTPStub.answer(host: "refused.test") { _, _ in .init(status: 401, [:]) }
        let areas = (0..<40).map { area($0, ids) }
        var verifier = verifier(host: "refused.test")
        let pace = RequestPace()
        verifier.client.pace = pace
        let answer = await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier)
        #expect(answer.failure?.code == "model.key_rejected")
        #expect(answer.finished.isEmpty)
        #expect(pace.failure?.code == "model.key_rejected")
        #expect(HTTPStub.bodies(host: "refused.test").count <= AreaSearch.remoteAreasAtOnce)
    }

    /// Twelve requests a minute, with a clock that jumps to the end of each wait.
    @Test(arguments: [true, false]) func aLimitAMinuteIsWaitedOutByEveryAreaTogether(saysWhen: Bool) async throws {
        let (store, ids) = try await photos(["a"])
        let clock = JumpingClock(), host = "limited-\(saysWhen).test", sent = Mutex([Int: Int]()), refused = Mutex(0), pauses = Mutex([Duration]())
        HTTPStub.answer(host: host) { _, _ in
            let second = Int(clock.now.offset.components.seconds)
            let isOver = sent.withLock { sent in
                if sent[second / 60, default: 0] == 12 { return true }
                sent[second / 60, default: 0] += 1
                return false
            }
            guard isOver else { return .init(clefAnswer(0.9)) }
            refused.withLock { $0 += 1 }
            return .init(status: 429, headers: saysWhen ? ["Retry-After": "\(60 - second % 60)"] : [:], [:])
        }
        var verifier = verifier(host: host)
        verifier.client.pace = RequestPace(clock: clock) { pause in pauses.withLock { $0.append(pause) } }
        let verified = await AreaSearch.verify((0..<30).map { area($0, ids) }, text: "a dog", perArea: 1, store: store, verifier: verifier).finished

        #expect(verified.map(\.matches.count) == Array(repeating: 1, count: 30))
        #expect(sent.withLock { $0.values.reduce(0, +) } == 30)
        // Each wait is shared: at most the requests already on their way are refused at its end.
        #expect(refused.withLock { $0 } <= pauses.withLock { $0.count } * AreaSearch.remoteAreasAtOnce)
        if saysWhen { #expect(pauses.withLock { $0.first } == .seconds(60)) }
    }

    @Test func aLimitThatNeverLiftsFailsAfterMoreThanAMinute() async throws {
        let clock = JumpingClock()
        HTTPStub.answer(host: "never.test") { _, _ in .init(status: 429, [:]) }
        let error = await #expect(throws: PoolError.self) {
            try await HTTP.post(URL(string: "https://never.test/v1")!, headers: [:], json: [:], pace: RequestPace(clock: clock))
        }
        #expect(error?.code == "model.remote_failed")
        #expect(clock.now.offset == .seconds(63))
        #expect(HTTPStub.bodies(host: "never.test").count == 7)
    }

    /// Two of every four requests are refused, faster than the other two are answered.
    @Test func aRefusalThatOvertakesAnAnswerDoesNotCountAgainstARunThatGoesOn() {
        let pace = RequestPace(clock: JumpingClock())
        for round in 0..<20 {
            #expect(pace.refused(in: round, retryAfter: nil))
            pace.answered()
        }
    }

    @Test func afterAFailureNoOtherRequestOfTheRunIsSent() async throws {
        let pace = RequestPace()
        HTTPStub.answer(host: "stopped.test") { _, _ in .init(["ok": true]) }
        pace.stop(.model(.keyRejected("no")))
        let error = await #expect(throws: PoolError.self) {
            try await HTTP.post(URL(string: "https://stopped.test/v1")!, headers: [:], json: [:], pace: pace)
        }
        #expect(error?.code == "model.key_rejected")
        #expect(HTTPStub.bodies(host: "stopped.test").isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aStopWhileAskingIsCancelled() async throws {
        let (store, ids) = try await photos(["a"])
        HTTPStub.answer(host: "busy.test") { _, _ in .init(status: 429, headers: ["Retry-After": "60"], [:]) }
        let areas = (0..<10).map { area($0, ids) }
        let asking = Task { await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "busy.test")) }
        while HTTPStub.bodies(host: "busy.test").isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        asking.cancel()
        #expect(await asking.value.failure == .cancelled)
    }

    @Test func aFailureKeepsTheAreasFinishedBeforeIt() async throws {
        let (store, ids) = try await photos(["a"])
        // A decider on this Mac is asked one photo at a time, so exactly six answers come before the failure.
        HTTPStub.answer(host: "127.0.0.1") { index, _ in index < 6 ? .init(clefAnswer(0.9)) : .init(status: 401, [:]) }
        let areas = (0..<10).map { area($0, ids) }
        let answer = await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "127.0.0.1"))

        #expect(answer.failure?.code == "model.key_rejected")
        #expect(answer.finished.map(\.feature) == Array(0..<6))
        #expect(answer.finished.allSatisfy { $0.matches.map(\.verified) == [0.9] })
    }

    @Test(.timeLimit(.minutes(1))) func aStopKeepsTheAreasFinishedBeforeIt() async throws {
        let (store, ids) = try await photos(["a"])
        HTTPStub.answer(host: "halted.test") { index, _ in index < 6 ? .init(clefAnswer(0.9)) : .init(status: 429, headers: ["Retry-After": "60"], [:]) }
        let areas = (0..<10).map { area($0, ids) }, done = Mutex(0)
        let asking = Task {
            await AreaSearch.verify(areas, text: "a dog", perArea: 1, store: store, verifier: verifier(host: "halted.test")) { count, _ in done.withLock { $0 = count } }
        }
        while done.withLock({ $0 }) < 6 { try await Task.sleep(for: .milliseconds(5)) }
        asking.cancel()

        let answer = await asking.value
        #expect(answer.failure == .cancelled)
        #expect(answer.finished.count == 6)
        #expect(answer.finished.map(\.feature) == answer.finished.map(\.feature).sorted())
    }

    /// A reader that knows only the error document still sees a failure, and no `data`.
    @Test func aPartialResultIsPartOfTheErrorDocument() throws {
        let areas = (0..<3).map { area($0, ["a"]) }
        let part = try #require(Output.PartialAreas(finished: [areas[1]], of: areas))
        let document = try #require(JSONSerialization.jsonObject(with: Data(Output.envelope(.cancelled, partial: part).utf8)) as? [String: Any])

        #expect(document["schema"] as? String == "pool.error/1" && document["success"] as? Bool == false && document["data"] == nil)
        let partial = try #require(document["partial"] as? [String: Any])
        #expect(partial["missing"] as? [Int] == [0, 2] && partial["totalCount"] as? Int == 3)
        #expect((partial["items"] as? [[String: Any]])?.map { $0["feature"] as? Int } == [1])

        #expect(Output.PartialAreas(finished: [], of: areas) == nil)
        #expect(!Output.envelope(.cancelled).contains("partial"))
    }
}
