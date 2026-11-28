public import Foundation
internal import Synchronization

/// Runs a child process without parking a thread on it. Cancelling the task terminates the child,
/// and the call then throws `.cancelled`.
public enum Subprocess: Sendable {
    public struct Result: Sendable {
        public let status: Int32
        /// Everything the child wrote to stdout.
        public let output: Data
    }

    /// `errorLine` gets each line of stderr as it arrives; without it stderr is dropped.
    public static func run(
        _ executable: URL, _ arguments: [String], errorLine: (@Sendable (String) -> Void)? = nil,
    ) async throws(PoolError) -> Result {
        if Task.isCancelled { throw .cancelled }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errorLine == nil ? FileHandle.nullDevice : errors
        let collected = Mutex(Data())
        let outputEnded = chunks(of: output) { chunk in collected.withLock { $0.append(chunk) } }
        let partial = Mutex(Data())
        let errorsEnded = errorLine.map { errorLine in
            chunks(of: errors) { chunk in
                let lines: [String] = partial.withLock { data in
                    data.append(chunk)
                    var lines = [String]()
                    while let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
                        lines.append(String(decoding: data[data.startIndex..<newline], as: UTF8.self))
                        data.removeSubrange(data.startIndex...newline)
                    }
                    return lines
                }
                for line in lines where !line.isEmpty { errorLine(line) }
            }
        }
        // `terminate` raises on a process that never launched, and a cancel can arrive before the launch.
        let phase = Mutex((launched: false, cancelled: false))
        let failure = Mutex<String?>(nil)
        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                let proceed = phase.withLock { state in
                    guard !state.cancelled else { return false }
                    do {
                        try process.run()
                        state.launched = true
                        return true
                    } catch {
                        failure.withLock { $0 = error.localizedDescription }
                        return false
                    }
                }
                if !proceed {
                    process.terminationHandler = nil
                    continuation.resume(returning: -1)
                }
            }
        } onCancel: {
            if phase.withLock({ state in state.cancelled = true; return state.launched }) { process.terminate() }
        }
        if Task.isCancelled || status == -1 {
            output.fileHandleForReading.readabilityHandler = nil
            errors.fileHandleForReading.readabilityHandler = nil
            if Task.isCancelled { throw .cancelled }
            throw .io("Could not run \(executable.lastPathComponent): \(failure.withLock { $0 } ?? "it did not start")")
        }
        // The child can exit before its last bytes are read: each pipe is read to its end, in order.
        for await _ in outputEnded { }
        if let errorsEnded, let errorLine {
            for await _ in errorsEnded { }
            let last = String(decoding: partial.withLock { $0 }, as: UTF8.self)
            if !last.isEmpty { errorLine(last) }
        }
        return Result(status: status, output: collected.withLock { $0 })
    }

    /// Hands a pipe's chunks to `receive` as they arrive; the returned stream ends when the pipe closes.
    private static func chunks(of pipe: Pipe, _ receive: @escaping @Sendable (Data) -> Void) -> AsyncStream<Void> {
        let (ended, end) = AsyncStream<Void>.makeStream()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            guard chunk.isEmpty else { return receive(chunk) }
            handle.readabilityHandler = nil
            end.finish()
        }
        return ended
    }
}
