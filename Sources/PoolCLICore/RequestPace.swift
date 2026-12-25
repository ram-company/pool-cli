import Foundation
import Synchronization

/// The pace one run's requests share. A provider that answers 429 pauses all of them together, so none spends its tries
/// on a limit another already met, and the first failure keeps the rest from being sent.
final class RequestPace: Sendable {
    /// Waits of 1, 2, 4… 32 s come to 63 s: longer than a limit counted by the minute.
    private static let mostPauses = 6

    private struct State {
        /// Pauses since the last answer.
        var pauses = 0
        /// Counts every pause, so requests sent before the same one count as one refusal.
        var round = 0
        var resumesAt = Duration.zero
        var failure: PoolError?
    }

    private let state = Mutex(State())
    private let elapsed: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let onPause: @Sendable (Duration) -> Void

    init<C: Clock>(clock: C = ContinuousClock(), onPause: @escaping @Sendable (Duration) -> Void = { _ in }) where C.Duration == Duration {
        let start = clock.now
        elapsed = { start.duration(to: clock.now) }
        sleep = { try await clock.sleep(for: $0) }
        self.onPause = onPause
    }

    /// Waits until a request may be sent, and returns the round it is sent in.
    func turn() async throws(PoolError) -> Int {
        while true {
            if Task.isCancelled { throw .cancelled }
            let now = elapsed()
            let (failure, wait, round) = state.withLock { ($0.failure, $0.resumesAt - now, $0.round) }
            if let failure { throw failure }
            guard wait > .zero else { return round }
            do { try await sleep(wait) } catch { throw .cancelled }
        }
    }

    /// A 429 to a request sent in `round`: pauses the run, for `retryAfter` at least, or returns false when it paused long enough.
    func refused(in round: Int, retryAfter: Duration?) -> Bool {
        let now = elapsed()
        let (goesOn, pause) = state.withLock { state -> (Bool, Duration?) in
            guard round == state.round else {
                state.resumesAt = max(state.resumesAt, now + (retryAfter ?? .zero))
                return (true, nil)
            }
            guard state.pauses < Self.mostPauses else { return (false, nil) }
            let wait = max(retryAfter ?? .zero, .seconds(1 << state.pauses))
            state.pauses += 1
            state.round += 1
            state.resumesAt = now + wait
            return (true, wait)
        }
        if let pause { onPause(pause) }
        return goesOn
    }

    /// Any answer is progress, also one a faster refusal of the same round came before.
    func answered() {
        state.withLock { $0.pauses = 0 }
    }

    var failure: PoolError? { state.withLock(\.failure) }

    /// The run failed: a request not sent yet fails the same way.
    func stop(_ error: PoolError) {
        state.withLock { if $0.failure == nil { $0.failure = error } }
    }
}
