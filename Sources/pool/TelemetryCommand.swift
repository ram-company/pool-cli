import ArgumentParser
import Darwin
import Foundation
import PoolCLICore
import Synchronization

/// What one run of `pool` leaves for the usage counts, and the send it starts.
enum RunRecord {
    /// The code of the error `runCommand` printed, for the event this run leaves.
    static let failure = Mutex<String?>(nil)
    static let started = ContinuousClock.now

    /// Why nothing is recorded, or nil: read each time, since a command may have just changed it.
    static var off: Telemetry.Off? {
        Telemetry.off(
            environment: ProcessInfo.processInfo.environment, settings: try? PoolSettings.load(),
            installed: Bundle.main.executableURL.map(InstalledCopy.isPlaced) ?? false)
    }

    /// Whether the line was one the parser took: a refused line's words may be anything.
    private static func parsedOrAsked(_ exitCode: Int32) -> Bool { exitCode != ExitCode.validationFailure.rawValue }

    /// The commands that leave nothing: telemetry's own, since a send must not queue the next send,
    /// uninstall, which must not write back the file it just removed or said it would, and the timing runs
    /// an install starts, which are pool's own processes and would also show the notice to a stderr nobody reads.
    private static let silent: Set<[String]> = [["telemetry"], ["uninstall"], ["models", "time-text"]]

    /// Whether a run of the command these words name is recorded at all.
    static func records(_ words: [String]) -> Bool {
        !silent.contains { words.starts(with: $0) }
    }

    /// Records this run as it ends. `command` is the command the parser settled on, nil for a line it
    /// refused: that line's words may be anything, so its options are left out. Nothing here may fail
    /// or slow the command.
    static func finish(exitCode: Int32, command: (any ParsableCommand.Type)?) {
        let reading = Usage.read(Argv.typed)
        let words = reading.path.dropFirst()
        // The debug print shows what would be recorded even where nothing is, a CI run included: it is
        // how anyone, and the end-to-end run, checks that an event holds nothing that was typed.
        let debug = ProcessInfo.processInfo.environment["POOL_TELEMETRY_DEBUG"].map { !$0.isEmpty && $0 != "0" } ?? false
        guard records(Array(words)), debug || off == nil else { return }
        // Help is every command's and --version is pool's own; both end the parse before there is a command to ask.
        // INVARIANT: the root takes no option besides those, and its description would hold every command's.
        let builtIn: Set<String> = words.isEmpty ? ["--help", "--version"] : ["--help"]
        let known = (command.flatMap { $0 == Pool.self ? nil : Pool.description(of: $0) }.map(Telemetry.options(in:)) ?? [])
            .union(parsedOrAsked(exitCode) ? builtIn : [])
        let elapsed = (ContinuousClock.now - started).components
        let event = Telemetry.Event(
            command: reading.stray != nil ? "unknown" : words.isEmpty ? "pool" : words.joined(separator: " "),
            options: Telemetry.optionNames(in: Argv.typed, known: known),
            outcome: failure.withLock { $0 } ?? (exitCode == 0 ? "ok" : "failed"),
            exitCode: exitCode, milliseconds: Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000),
            interactive: isatty(STDOUT_FILENO) == 1, version: ToolVersion.current ?? "unknown")
        if debug {
            return printError("telemetry: " + Output.json(event) + "\n")
        }
        guard (try? Telemetry().record(event, notice: { printError(Telemetry.notice + "\n") })) == true else { return }
        startSend()
    }

    /// Starts `pool telemetry flush` as a process of its own, in its own session and with no file of
    /// this one's, so the command ends without waiting for the network and no pipe is held open.
    private static func startSend() {
        guard let path = Bundle.main.executablePath else { return }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { return }
        defer { posix_spawnattr_destroy(&attributes) }
        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            posix_spawn_file_actions_addopen(&actions, descriptor, "/dev/null", O_RDWR, 0)
        }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var arguments: [UnsafeMutablePointer<CChar>?] = [path, TelemetryCommand.configuration.commandName ?? "telemetry", "flush"].map { strdup($0) } + [nil]
        defer { for argument in arguments { free(argument) } }
        var process = pid_t()
        _ = posix_spawn(&process, path, &actions, &attributes, &arguments, environ)
    }
}

struct TelemetryCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "telemetry",
        abstract: "Anonymous usage counts: whether they are on, what is waiting to be sent, and how to turn them off.",
        discussion: """
            pool records one small event per command: the command, the options used by name, how it ended, how long it took, \
            and the versions of pool and macOS. Never a search text, a path, a photo, an album or a person's name. They go to \
            telemetry.pool.day with a random install id. `pool telemetry disable`, DO_NOT_TRACK=1 or POOL_TELEMETRY=0 turns \
            them off; a CI run and a development build record nothing. POOL_TELEMETRY_DEBUG=1 prints an event instead of keeping it.
            """,
        subcommands: [Status.self, Enable.self, Disable.self, Flush.self],
        defaultSubcommand: Status.self,
    )

    struct Status: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Whether usage counts are recorded, and exactly what is waiting to be sent.")
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                let status = try Telemetry().status(off: RunRecord.off)
                guard format == .table else { return print(Output.envelope("pool.telemetry/1", status)) }
                print(status.off.map { "Telemetry is off: \($0.sentence)." } ?? "Telemetry is on. `pool telemetry disable` turns it off.")
                print("Sent to \(status.endpoint) with install id \(status.installID ?? "none yet").")
                print(status.queued.isEmpty ? "Nothing is waiting to be sent." : "Waiting to be sent:")
                for event in status.queued { print("  " + Output.json(event)) }
            }
        }
    }

    struct Enable: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Record usage counts again.")
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                var settings = try PoolSettings.load()
                try settings.set("telemetry.enabled", to: nil)
                try settings.save()
                // The setting is one of several switches: say what holds now, not what was just written.
                let message = RunRecord.off.map { "The setting is on, but telemetry stays off: \($0.sentence)." }
                    ?? "Telemetry is on. `pool telemetry` shows what is sent."
                printDone(message, format: format)
            }
        }
    }

    struct Disable: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Stop recording usage counts, and forget the install id and whatever was waiting.")
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                var settings = try PoolSettings.load()
                try settings.set("telemetry.enabled", to: "false")
                try settings.save()
                try Telemetry().erase()
                printDone("Telemetry is off. The install id and anything waiting to be sent were removed.", format: format)
            }
        }
    }

    /// What `RunRecord.startSend` runs. Prints nothing: nobody is reading.
    struct Flush: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Send what is waiting.", shouldDisplay: false)

        func run() async throws {
            guard RunRecord.off == nil else { return }
            try? await Telemetry().flush()
        }
    }
}
