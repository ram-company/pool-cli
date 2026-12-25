public import CoreGraphics
public import Foundation
@_spi(PoolCLI) import PoolIndexSQLite
@_spi(PoolCLI) import PoolSearch

/// Asks a decision model whether a photo belongs in a search for a text. Its answer is a
/// probability, so one threshold holds for every text, unlike a similarity score. The question is
/// graded (unrelated, related, shows it): asked only "does it show this", Clef rejects a board
/// leaning on a ramp from "skateboarding", which a person searching wants. Opt-in: the photo goes to
/// the decider's provider, which is Ollama on this Mac unless configured otherwise.
public struct ClefVerifier: Sendable {
    public static let threshold = 0.5

    var client: DecisionClient

    public init(client: DecisionClient) {
        self.client = client
    }

    /// The probability that `image` belongs in a search for `text`: it shows it, or its objects,
    /// place or people.
    public func probability(that image: CGImage, shows text: String) async throws(PoolError) -> Double {
        let reply = try await client.ask(state: "A photo from a person's own photo library.", photo: image, questions: [
            "match": .score(instructions: "How well does this photo match a search for \u{201C}\(text)\u{201D}?", levels: [
                "Unrelated: nothing of it is in the photo",
                "Related: its objects, place or people are there, without the thing itself happening",
                "Shows it",
            ]),
        ])
        guard let unrelated = reply.answers["match"]?.probabilities["0"] else { throw .verifier("the answer had no probability") }
        return 1 - unrelated
    }
}

extension AreaSearch {
    /// How many areas ask a remote decider at once, as `pool label` asks by default. A model on this Mac answers one
    /// photo at a time.
    static let remoteAreasAtOnce = 4

    /// Keeps, per area, the first `perArea` candidates (in rank order) Clef says show `text`, so a
    /// rejected pick makes room for the next one. A video is judged on its best moment.
    /// A failure or a stop comes back with the areas finished before it: their answers are paid for.
    @_spi(PoolCLI) public static func verify(
        _ results: [AreaResult],
        text: String,
        perArea: Int,
        store: PhotoStore,
        verifier: ClefVerifier,
        progress: @Sendable (Int, Int) -> Void = { _, _ in },
        paused: @escaping @Sendable (Duration) -> Void = { _ in },
    ) async -> (finished: [AreaResult], failure: PoolError?) {
        var verifier = verifier
        let pace = verifier.client.pace ?? RequestPace(onPause: paused)
        verifier.client.pace = pace
        let paced = verifier
        let atOnce = verifier.client.provider.isRemote ? remoteAreasAtOnce : 1
        return await withTaskGroup(of: (index: Int, answer: Result<AreaResult, PoolError>).self) { group in
            var finished = [Int: AreaResult](), asking = 0
            var inOrder: [AreaResult] { results.indices.compactMap { finished[$0] } }
            // The first failure ends the command: no other area is started after it.
            func failed(_ error: PoolError) async -> (finished: [AreaResult], failure: PoolError?) {
                // Read first: a cancelled area reports its cancellation to the pace too.
                let first = pace.failure ?? error
                group.cancelAll()
                // An area answered in full meanwhile counts too.
                for await (index, answer) in group { finish(index, answer) }
                return (inOrder, first)
            }
            func finish(_ index: Int, _ answer: Result<AreaResult, PoolError>) {
                asking -= 1
                guard case .success(let area) = answer else { return }
                finished[index] = area
                progress(finished.count, results.count)
            }
            for (index, result) in results.enumerated() {
                if asking == atOnce, let (index, answer) = await group.next() {
                    finish(index, answer)
                    if case .failure(let error) = answer { return await failed(error) }
                }
                if let error = pace.failure { return await failed(error) }
                // One area's photos load at a time: more at once from iCloud could run past their deadline, and a pick
                // without its photo is skipped.
                let images: [String: CGImage]
                switch await loaded(result, store: store) {
                case .success(let all): images = all
                case .failure(let error): return await failed(error)
                }
                asking += 1
                // The answer comes whole from `asked`: Swift 6.4.2 miscompiles a typed catch in this closure under -O.
                group.addTask { (index, await asked(result, images: images, text: text, perArea: perArea, verifier: paced, pace: pace)) }
            }
            for await (index, answer) in group {
                finish(index, answer)
                if case .failure(let error) = answer { return await failed(error) }
            }
            return (inOrder, nil)
        }
    }

    private static func loaded(_ result: AreaResult, store: PhotoStore) async -> Result<[String: CGImage], PoolError> {
        do throws(PoolError) {
            let records = try fromIndex { () throws(IndexError) in try store.records(ids: result.matches.map(\.id)) }
            let moments = Dictionary(result.matches.compactMap { hit in hit.moment.map { (hit.id, $0) } }, uniquingKeysWith: { first, _ in first })
            return .success(try await Images.loadAll(records, longSide: DecisionClient.longSide, moments: moments))
        } catch {
            return .failure(error)
        }
    }

    private static func asked(
        _ result: AreaResult, images: [String: CGImage], text: String, perArea: Int, verifier: ClefVerifier, pace: RequestPace,
    ) async -> Result<AreaResult, PoolError> {
        var kept = [AreaHit]()
        do throws(PoolError) {
            for var hit in result.matches where kept.count < perArea {
                if Task.isCancelled { throw .cancelled }
                guard let image = images[hit.id] else { continue }
                let probability = try await verifier.probability(that: image, shows: text)
                guard probability >= ClefVerifier.threshold else { continue }
                hit.verified = (probability * 1000).rounded() / 1000
                kept.append(hit)
            }
        } catch {
            // The group sees this only once the next area's photos have loaded; the other areas stop asking now.
            pace.stop(error)
            return .failure(error)
        }
        var result = result
        result.matches = kept
        return .success(result)
    }
}
