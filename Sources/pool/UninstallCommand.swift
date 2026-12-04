import ArgumentParser
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolIndexSQLite

struct UninstallCommand: AsyncParsableCommand, NeedsAgreement {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Remove everything pool keeps on this Mac; without --yes it only lists what would go.",
        discussion: "Removes the background service, the index, models and place files, the names given to people, the settings, the log, the keys pool stored, its temporary folders and its privacy grants, then the program when pool's installer put it there. It never asks: --yes is the person's agreement.",
    )

    @Flag(help: "The person's agreement to remove it all, the names they gave people included. Never add it without their yes.")
    var yes = false

    @OptionGroup var output: DocumentOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [yes] () throws(PoolError) in
            let uninstall = Uninstall(locations: Self.locations, host: Self.host)
            let report = yes
                ? await uninstall.run { pid in Progress.line("Waiting for the indexer (pid \(pid)) to finish its pass") }
                : uninstall.plan()
            Progress.finish()
            let failure = report.failure
            // One document a command: when something failed or was cancelled, the error is that document.
            if format == .table {
                Self.printTable(report)
            } else if failure == nil {
                struct Document: Encodable {
                    let applied: Bool; let cancelled: Bool; let items: [Uninstall.Item]; let totalCount: Int; let totals: Uninstall.Totals
                    let program: Uninstall.Program; let message: String
                }
                print(Output.envelope("pool.uninstall/1", Document(
                    applied: report.applied, cancelled: report.cancelled, items: report.items, totalCount: report.totalCount,
                    totals: report.totals, program: report.program, message: Self.sentence(report))))
            }
            if report.cancelled {
                // The cancelled error's hint is shared by every command, so what is left is a read-only `next`.
                let left = [Next("pool uninstall", why: "Lists what is left; removing it is the person's decision.")]
                if format == .table { printFailure(.cancelled, next: left) } else { print(Output.envelope(.cancelled, next: left)) }
                Darwin.exit(PoolError.cancelled.exitCode)
            }
            if let failure { throw failure }
        }
    }

    static var locations: Uninstall.Locations {
        let index = PhotoStore.location, settings = PoolSettings.location
        return Uninstall.Locations(
            data: PoolData.directory, index: index.url, indexOverride: index.variable, settings: settings.url, settingsOverride: settings.variable,
            logs: ServiceCommand.log.deletingLastPathComponent(), logFiles: [ServiceCommand.log.lastPathComponent], serviceLabel: ServiceCommand.label, servicePlist: ServiceCommand.plist,
            temporary: FileManager.default.temporaryDirectory, bundleIdentifier: Bundle.main.bundleIdentifier,
        )
    }

    static var host: Uninstall.Host {
        Uninstall.Host(
            serviceLoaded: { ServiceCommand.state != .notLoaded },
            stopService: { () throws(PoolError) in try ServiceCommand.stop() },
            resetPrivacy: { identifier throws(PoolError) in
                let result = try await Subprocess.run(URL(filePath: "/usr/bin/tccutil"), ["reset", "All", identifier])
                guard result.status == 0 else { throw .io("tccutil exited with status \(result.status)") }
            },
            program: runningProgram,
        )
    }

    static func sentence(_ report: Uninstall.Report) -> String {
        let size = ByteCountFormatter.string(fromByteCount: report.totals.bytes, countStyle: .file)
        var parts = [String]()
        if report.cancelled {
            parts.append("Stopped by Ctrl-C after removing \(report.totals.removed) items; the rest is untouched.")
        } else if report.applied {
            parts.append(report.totals.removed == 0 ? "Nothing of pool was left to remove." : "Removed \(report.totals.removed) items (\(size)).")
        } else if report.totals.wouldRemove == 0 {
            parts.append("Nothing of pool is left on this Mac.")
        } else {
            parts.append("Would remove \(report.totals.wouldRemove) items (\(size)); nothing was changed. `pool uninstall --yes` removes them, and only the person may decide that.")
        }
        if report.totals.kept > 0 {
            parts.append("Folders that hold files pool did not write stay, with those files.")
        }
        if !report.program.installedCopy {
            parts.append("The program at \(report.program.path) belongs to whatever installed it, so it stays.")
        }
        if let privacy = report.items.first(where: { $0.kind == .privacy && $0.state == .failed }) {
            parts.append("The privacy grants could not be reset (\(privacy.reason ?? "unknown reason")); System Settings > Privacy & Security lists them.")
        }
        return parts.joined(separator: " ")
    }

    static func printTable(_ report: Uninstall.Report) {
        var lines = [["state", "kind", "size", "path or name"]]
        for item in report.items {
            let state = item.state == .wouldRemove ? "would remove" : item.state.rawValue
            let size = item.bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? ""
            let note = item.kept.flatMap { $0 > 0 ? "\($0) entries pool did not write" : nil } ?? item.reason
            let name = Output.terminalSafe(item.name) + (note.map { " (\(Output.terminalSafe($0)))" } ?? "")
            lines.append([state, item.kind.rawValue, size, name])
        }
        let widths = (0..<3).map { column in lines.map { $0[column].count }.max() ?? 0 }
        for line in lines {
            print((zip(line.prefix(3), widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) } + [line[3]]).joined(separator: "  "))
        }
        if report.failure == nil || report.cancelled { print(Output.terminalSafe(sentence(report))) }
    }
}
