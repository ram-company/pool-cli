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

    let client: DecisionClient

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
    @_spi(PoolCLI) public static func verify(
        _ results: [AreaResult],
        text: String,
        perArea: Int,
        store: PhotoStore,
        verifier: ClefVerifier,
        progress: @Sendable (Int, Int) -> Void = { _, _ in },
    ) async throws(PoolError) -> [AreaResult] {
        let answers = await withTaskGroup(of: (index: Int, answer: Result<AreaResult, PoolError>).self) { group in
            var pending = results.enumerated().makeIterator()
            func addNext() {
                guard let (index, result) = pending.next() else { return }
                group.addTask {
                    do {
                        return (index, .success(try await verified(result, text: text, perArea: perArea, store: store, verifier: verifier)))
                    } catch {
                        return (index, .failure(PoolError.wrap(error)))
                    }
                }
            }
            for _ in 0..<(verifier.client.provider.isRemote ? remoteAreasAtOnce : 1) { addNext() }
            var answers = [Int: Result<AreaResult, PoolError>]()
            for await (index, answer) in group {
                answers[index] = answer
                // The first failure ends the command: no other photo is sent after it.
                if case .failure = answer {
                    group.cancelAll()
                    return [answer]
                }
                progress(answers.count, results.count)
                addNext()
            }
            return results.indices.compactMap { answers[$0] }
        }
        return try answers.map { answer throws(PoolError) in try answer.get() }
    }

    private static func verified(
        _ result: AreaResult, text: String, perArea: Int, store: PhotoStore, verifier: ClefVerifier,
    ) async throws(PoolError) -> AreaResult {
        let records = try fromIndex { () throws(IndexError) in try store.records(ids: result.matches.map(\.id)) }
        let moments = Dictionary(result.matches.compactMap { hit in hit.moment.map { (hit.id, $0) } }, uniquingKeysWith: { first, _ in first })
        let images = try await Images.loadAll(records, longSide: DecisionClient.longSide, moments: moments)
        var kept = [AreaHit]()
        for var hit in result.matches where kept.count < perArea {
            if Task.isCancelled { throw .cancelled }
            guard let image = images[hit.id] else { continue }
            let probability = try await verifier.probability(that: image, shows: text)
            guard probability >= ClefVerifier.threshold else { continue }
            hit.verified = (probability * 1000).rounded() / 1000
            kept.append(hit)
        }
        var result = result
        result.matches = kept
        return result
    }
}
