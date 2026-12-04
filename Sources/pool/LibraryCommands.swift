import ArgumentParser
import Foundation
@_spi(PoolCLI) import PoolCLICore

/// What every command that changes a library takes.
struct ChangeOptions: ParsableArguments {
    @Flag(name: .customLong("dry-run"), help: "Say what would change and change nothing.")
    var dryRun = false

    @Option(help: ArgumentHelp("How long to wait for the person's answer when macOS asks them at the Mac whether pool may make the change.", valueName: "seconds"))
    var wait = 90

    @OptionGroup var output: DocumentOptions
}

/// What a command takes whose change pool cannot take back: the person's agreement.
struct AgreementOptions: ParsableArguments {
    @Flag(help: "The person's agreement to a change pool cannot take back. Never add it without their yes; without it the command only says what it would do.")
    var yes = false

    @Flag(name: .customLong("ask-again"), help: "Ask although an earlier change may still be waiting on the person's answer. Add it only when they said no to that one, or no question is on the Mac's screen.")
    var askAgain = false
}

/// Runs one change through the desk and prints what it did, or what it would do.
func runChange(_ action: LibraryDesk.Action, photos ids: [String] = [], _ change: ChangeOptions, _ agreement: AgreementOptions? = nil) async throws {
    let format = change.output.resolved
    try await runCommand(format: format) { () throws(PoolError) in
        guard change.wait > 0 else { throw .query(.invalidArgument("--wait takes a number of seconds above 0.")) }
        let ids = try Argv.photoIDs(ids)
        let (store, _) = try makeStore()
        let desk = LibraryDesk(store: store, patience: .seconds(change.wait)) { id throws(PoolError) in
            do throws(SourceError) {
                // A change goes through PhotoKit's public API alone.
                return try AssetSources.source(id: id, photoLibrary: PhotoLibrarySource())
            } catch {
                throw PoolError(error)
            }
        }
        let preview = change.dryRun || (action.needsAgreement && agreement?.yes != true)
        let report = try await desk.run(action, photos: ids, preview: preview, askAgain: agreement?.askAgain ?? false)
        var next = [Next]()
        if !report.applied, case .delete = action {
            let shown = ids.prefix(48).map(Argv.quoted).joined(separator: " ")
            next.append(Next("pool sheet \(shown) --out \(Next.sheetFile("pool-to-delete.jpg"))", why: "Writes \(ids.count > 48 ? "the first 48" : "them") to one picture to show the person; deleting is this command with --yes, their decision."))
        }
        guard format == .table else { return print(Output.envelope("pool.change/1", report, next: next)) }
        print(Output.terminalSafe(report.message))
        // Printed whole however long: pool keeps no record of what it changed.
        if !report.undo.isEmpty { print((["To take it back:"] + report.undo.map(Output.terminalSafe)).joined(separator: "\n")) }
        printNext(next)
    }
}

struct ChangesCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "changes",
        abstract: "What pool changed in the library, newest first, each with the commands that take it back.",
        discussion: "A record to read: nothing replays it. A change marked unanswered is one macOS asked the person about and pool stopped waiting for; the question may still be on the Mac's screen.",
    )

    @OptionGroup var list: ListWord

    @Option(parsing: .unconditional, help: ArgumentHelp("How many to print, \(PageOptions.limitHelp).", valueName: "n"))
    var limit = 20

    @Option(parsing: .unconditional, help: ArgumentHelp(PageOptions.offsetHelp, valueName: "n"))
    var offset = 0

    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, limit, offset] () throws(PoolError) in
            try list.check("pool changes")
            try Paging.check(limit: limit, offset: offset)
            let all = try ChangeLog().entries()
            let shown = Array(all.reversed().dropFirst(offset).prefix(limit))
            let stamp = ISO8601DateFormatter()
            let more = Next.page(offset: offset, shown: shown.count, of: all.count, "changes")
            printList("pool.changes/1", shown, totalCount: all.count, more: more, format: format, id: { stamp.string(from: $0.date) }) {
                if all.isEmpty { printError("pool has changed nothing in the library yet.\n") }
                for entry in shown {
                    print("\(stamp.string(from: entry.date))  \(entry.state.rawValue)  \(entry.change)  \(Output.terminalSafe(entry.message))")
                    for command in entry.undo { print("    undo: \(Output.terminalSafe(command))") }
                }
            }
        }
    }
}

struct DeleteCommand: AsyncParsableCommand, NeedsAgreement {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete photos from the library; without --yes it only says what it would delete.",
        discussion: "The photos go to Photos' Recently Deleted, where the person can recover them for about 30 days; with iCloud Photos they go from every device. --yes is the person's agreement. macOS then asks them once more at the Mac: pool waits for that answer and cannot give it.",
    )

    @Argument(help: ArgumentHelp("Photo ids, as `pool search --format ids` prints them, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
    @OptionGroup var agreement: AgreementOptions
    @OptionGroup var change: ChangeOptions

    func run() async throws { try await runChange(.delete, photos: ids, change, agreement) }
}

struct FavoriteCommand: AsyncParsableCommand, Writes {
    static let configuration = CommandConfiguration(commandName: "favorite", abstract: "Mark photos as favourites in the library.")

    @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
    @OptionGroup var change: ChangeOptions

    func run() async throws { try await runChange(.favorite, photos: ids, change) }
}

struct UnfavoriteCommand: AsyncParsableCommand, Writes {
    static let configuration = CommandConfiguration(commandName: "unfavorite", abstract: "Take photos out of the library's favourites.")

    @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
    @OptionGroup var change: ChangeOptions

    func run() async throws { try await runChange(.unfavorite, photos: ids, change) }
}

struct HideCommand: AsyncParsableCommand, NeedsAgreement {
    static let configuration = CommandConfiguration(
        commandName: "hide",
        abstract: "Hide photos in Photos' Hidden album; without --yes it only says what it would hide.",
        discussion: "Nothing is deleted, but pool cannot show a hidden photo again: Photos stops showing it to pool, so only the person can, in Photos' Hidden album. --yes is the person's agreement, and macOS then asks them once more at the Mac.",
    )

    @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
    @OptionGroup var agreement: AgreementOptions
    @OptionGroup var change: ChangeOptions

    func run() async throws { try await runChange(.hide, photos: ids, change, agreement) }
}

extension AlbumsCommand {
    struct Create: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Make a new album in Photos, with photos in it or empty.")

        @Argument(help: "The album's title.") var title: String
        @Argument(help: ArgumentHelp("Photo ids to put in it, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String] = []
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.createAlbum(title: title), photos: ids, change) }
    }

    struct Rename: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Give an album another title.")

        @Argument(help: "The album, by title or id.") var album: String
        @Argument(help: "The new title.") var title: String
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.renameAlbum(album, title: title), change) }
    }

    struct Delete: AsyncParsableCommand, NeedsAgreement {
        static let configuration = CommandConfiguration(
            abstract: "Delete an album, never its photos; without --yes it only says what it would delete.",
            discussion: "The photos stay in the library. --yes is the person's agreement, and macOS then asks them once more at the Mac. The result prints the command that makes an album of that title again from the photos it held; it is a new album with a new id.",
        )

        @Argument(help: "The album, by title or id.") var album: String
        @OptionGroup var agreement: AgreementOptions
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.deleteAlbum(album), change, agreement) }
    }

    struct Add: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Put photos into an album.")

        @Argument(help: "The album, by title or id.") var album: String
        @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.addToAlbum(album), photos: ids, change) }
    }

    struct Remove: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Take photos out of an album; they stay in the library.")

        @Argument(help: "The album, by title or id.") var album: String
        @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.removeFromAlbum(album), photos: ids, change) }
    }

    struct Move: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Move photos from one album into another, in one step.")

        @Argument(help: "The album they leave, by title or id.") var from: String
        @Argument(help: "The album they go into, by title or id.") var to: String
        @Argument(help: ArgumentHelp("Photo ids, or `-` to read them from stdin, one a line.", valueName: "ids")) var ids: [String]
        @OptionGroup var change: ChangeOptions

        func run() async throws { try await runChange(.moveBetweenAlbums(from: from, to: to), photos: ids, change) }
    }
}
