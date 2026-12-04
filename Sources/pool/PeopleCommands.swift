import ArgumentParser
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolFaces

struct PeopleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "people",
        abstract: "The people in your photos: list them, name groups of faces, and fix mistakes.",
        discussion: """
            `pool index --people` finds faces and groups them; nothing about faces leaves this Mac. `pool people groups --unnamed` lists the \
            groups nobody named, `pool people sheet g12 --out faces.jpg` shows a group's best faces, and \
            `pool people name g12 "Anna"` names it; `pool people rename Anna "Anna K"` changes a name later. People already named \
            in Photos are listed too. A group is `g` and its number, a face `f` and its number, a person their name or id. \
            Names and merges are kept apart from the index, so they survive a rebuilt index.
            """,
        subcommands: [
            List.self, Groups.self, Sheet.self, Name.self, Rename.self, Merge.self, RemoveFace.self, RemovePhoto.self, Different.self,
            Ignore.self, Unignore.self, Undo.self, Review.self, Models.self, Score.self,
        ],
        defaultSubcommand: List.self,
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Everyone with a name, named here or in Photos, for `--person` (`me` is the owner).")

        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [page] () throws(PoolError) in
                let all = try desk().list()
                let (people, more) = try page.page(of: all, "people")
                var next = people.first.map { first in
                    // `--person=Name`: a name that starts with a dash must stay a value.
                    [Next("pool search --person=\(Argv.quoted(first.kind == "me" ? "me" : first.name)) --limit 20", why: "Lists those photos; add text to search inside them.")]
                } ?? []
                next.append(PeopleDesk.unnamedGroups)
                printList("pool.people/1", people, totalCount: all.count, next: next, more: more, format: format, id: \.id) {
                    for person in people {
                        let count = String(person.photos).padding(toLength: 7, withPad: " ", startingAt: 0)
                        let kind = person.kind.padding(toLength: 8, withPad: " ", startingAt: 0)
                        print("\(count)\(kind)\(person.id.padding(toLength: 10, withPad: " ", startingAt: 0))\(Output.terminalSafe(person.name))")
                    }
                    if all.isEmpty { printNext([PeopleDesk.findFaces]) }
                }
            }
        }
    }

    struct Groups: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Groups of faces that look like one person, largest first.")

        @Flag(help: "Only groups without a name that are not ignored.") var unnamed = false
        @Option(help: ArgumentHelp("Only groups with at least this many faces. 1 by default, so a listing leaves no group out; `pool people review` starts at 5, the groups worth a person's time.", valueName: "n")) var minFaces = 1
        @OptionGroup var paging: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [unnamed, minFaces, paging] () throws(PoolError) in
                try Paging.check(limit: paging.limit, offset: paging.offset)
                let (all, everyGroup) = try desk().groupListing(unnamed: unnamed, minimumFaces: minFaces)
                let (page, more) = try paging.page(of: all, "groups")
                // A read only: naming needs the person's answer, so it is told in words, never offered as a command to run.
                let next = page.first(where: { $0.person == nil && !$0.ignored }).map { first in
                    [Next("pool people sheet \(first.id) --out \(Next.sheetFile("pool-faces.jpg"))", why: "Its best faces in one picture: show it to the person and ask who it is. Naming it then is `pool people name \(first.id) \"<name>\"`.")]
                } ?? []
                struct Whole: Encodable { let allGroups: Int }
                printList("pool.people.groups/1", page, totalCount: all.count, extra: Whole(allGroups: everyGroup), next: next, more: more, format: format, id: \.id) {
                    for group in page {
                        let who = group.person.map { Output.terminalSafe($0) + (group.suggested ? " (from Photos)" : "") }
                            ?? group.looksLike.map { "looks like \(Output.terminalSafe($0.name)) (\(String(format: "%.2f", $0.similarity)))" }
                            ?? (group.ignored ? "ignored" : "")
                        print("\(group.id.padding(toLength: 8, withPad: " ", startingAt: 0))\(String(group.faces).padding(toLength: 7, withPad: " ", startingAt: 0))\(String(group.photos).padding(toLength: 7, withPad: " ", startingAt: 0))\(who)")
                    }
                    let whole = all.count == everyGroup ? "" : " these filters leave, of \(everyGroup) in all"
                    printError("\(page.count) of \(all.count) groups\(whole) (id, faces, photos, who)\n")
                }
            }
        }
    }

    struct Sheet: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "The best faces of groups or people on one labelled sheet.",
            discussion: "Best means eyes open where that can be told, facing the camera, large and sharp. A group's last face, marked `?`, is the one least like the rest: when it is someone else, the group is mixed.",
        )

        @Argument(help: "Groups (g12) or people (a name or id).") var targets: [String]
        @Option(help: ArgumentHelp("Where to write the JPEG.", valueName: "file.jpg")) var out = "pool-faces.jpg"
        @Option(help: ArgumentHelp("Faces per group or person; fewer when 48 would not fit them all.", valueName: "n")) var count: Int?
        @Option(help: ArgumentHelp("Cell size.", valueName: "pixels")) var cell = 240
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [targets, out, count, cell] () throws(PoolError) in
                guard (64...640).contains(cell) else { throw .query(.invalidArgument("--cell is 64 to 640 pixels.")) }
                let url = URL(filePath: (out as NSString).expandingTildeInPath)
                let faces = try await desk().sheet(for: targets, to: url, count: count, cell: cell)
                if format == .table {
                    print(url.path)
                } else {
                    struct Data: Encodable { let path: String; let faces: [PeopleDesk.SheetFace] }
                    let first = targets[0]
                    // Naming waits for the person's answer, so it is told in words: nothing here names anyone when run as printed.
                    print(Output.envelope("pool.people.sheet/1", Data(path: url.path, faces: faces), next: [
                        Next("pool people groups --unnamed", why: "The other groups nobody has named. Once the person looking at the sheet says who this is, name it with `pool people name \(Argv.quoted(first)) \"<name>\"`."),
                        Next("pool people ignore \(Argv.quoted(first))", why: "When the person says it is nobody they care about."),
                    ]))
                }
            }
        }
    }

    struct Name: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(
            abstract: "Say who a group of faces is.",
            discussion: "A name someone already has is refused, so two people never end up as one by a typo: add --merge to say this group is that person too.",
        )

        @Argument(help: "The group, e.g. g12.") var group: String
        @Argument(help: "The person's name.") var name: String
        @Flag(help: "The name belongs to someone already: this group is that person too.") var merge = false
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [group, name, merge] () throws(PoolError) in
                finish(try desk().name(group, as: name, merge: merge), format: format)
            }
        }
    }

    struct Rename: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(
            abstract: "Change what a person goes by.",
            discussion: "Their faces, photos and every decision about them stay as they are, and `pool people undo` takes the rename back. A name someone else has is refused: saying two people are one is `pool people merge`.",
        )

        @Argument(help: "The person: a name or id from `pool people`.") var person: String
        @Argument(help: ArgumentHelp("The name to go by from now on.", valueName: "new-name")) var name: String
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [person, name] () throws(PoolError) in
                finish(try desk().rename(person, to: name), format: format)
            }
        }
    }

    struct Merge: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Say groups or people are the same person as someone with a name.")

        @Argument(help: "Groups (g12) or people to merge.") var targets: [String]
        @Option(help: ArgumentHelp("The person they are: a name or id from `pool people`.", valueName: "person")) var into: String
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [targets, into] () throws(PoolError) in
                finish(try desk().merge(targets, into: into), format: format)
            }
        }
    }

    /// Whom a removal is about. `--from` was the spelling before it came to mean a date everywhere.
    struct Whom: ParsableArguments {
        @Option(help: ArgumentHelp("The person: a name or id from `pool people`.", valueName: "name|id")) var person: String?
        @Option(help: .hidden) var from: String?

        var resolved: String {
            get throws(PoolError) {
                guard let person = person ?? from else { throw .query(.invalidArgument("Say who it is not: --person <name|id>.")) }
                return person
            }
        }
    }

    struct RemoveFace: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(commandName: "remove-face", abstract: "Say one face is not this person.")

        @Argument(help: "The face, e.g. f340, as `pool people sheet` labels it.") var face: String
        @OptionGroup var whom: Whom
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [face, whom] () throws(PoolError) in
                finish(try desk().removeFace(face, from: try whom.resolved), format: format)
            }
        }
    }

    struct RemovePhoto: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(commandName: "remove-photo", abstract: "Say this person is not in a photo.")

        @Argument(help: "The photo's id.") var photo: String
        @OptionGroup var whom: Whom
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [photo, whom] () throws(PoolError) in
                finish(try desk().removePhoto(photo, from: try whom.resolved), format: format)
            }
        }
    }

    struct Different: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Say two groups or people are different people: never merged, never suggested as one.")

        @Argument(help: "A group (g12) or person.") var one: String
        @Argument(help: "Another group or person.") var other: String
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [one, other] () throws(PoolError) in
                finish(try desk().different(one, other), format: format)
            }
        }
    }

    struct Ignore: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Leave a group out: nobody the person cares about.")

        @Argument(help: "The group, e.g. g12.") var group: String
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [group] () throws(PoolError) in
                finish(try desk().ignore(group), format: format)
            }
        }
    }

    struct Unignore: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Bring an ignored group back.")

        @Argument(help: "The group, e.g. g12.") var group: String
        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [group] () throws(PoolError) in
                finish(try desk().unignore(group), format: format)
            }
        }
    }

    struct Undo: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Take back the last name, rename, merge, removal or ignore.")

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { () throws(PoolError) in
                finish(try desk().undo(), format: format)
            }
        }
    }

    struct Models: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "The models that tell faces apart: macOS's own, and open ones pool can install.",
            subcommands: [ListModels.self, Install.self, Remove.self],
            defaultSubcommand: ListModels.self,
        )

        struct ListModels: AsyncParsableCommand {
            static let configuration = CommandConfiguration(commandName: "list", abstract: "List the face models and which are installed.")

            @OptionGroup var page: PageOptions
            @OptionGroup var output: OutputOptions

            func run() async throws {
                let format = output.resolved
                try await runCommand(format: format) { [page] () throws(PoolError) in
                    // `installed` as for search models: for macOS's own it means this macOS has it.
                    struct Row: Encodable { let id: String; let name: String; let summary: String; let license: String; let installed: Bool }
                    var all = [Row(
                        id: FaceEmbedders.apple, name: "macOS face vector", summary: "What macOS makes for its own Photos app; nothing to install. The default where this macOS has it.",
                        license: "part of macOS", installed: macInternals.faces.appleIsAvailable)]
                    all += FaceModel.catalog.map { Row(id: $0.id, name: $0.name, summary: $0.summary, license: $0.license, installed: $0.isInstalled) }
                    // A program the settings name answers for itself; one that cannot says why in its row.
                    var connectors = [(id: String, installed: Bool)]()
                    for connector in try macInternals.faceConnectors() {
                        if Task.isCancelled { throw PoolError.cancelled }
                        defer { connectors.append((connector.id, all.last?.installed ?? false)) }
                        do throws(PoolError) {
                            let session = try connector.start()
                            defer { session.close() }
                            let hello = session.hello
                            all.append(Row(id: connector.id, name: Output.terminalSafe(hello.name), summary: Output.terminalSafe(hello.summary ?? ""), license: Output.terminalSafe(hello.license), installed: hello.installed))
                        } catch {
                            if error == .cancelled { throw error }
                            all.append(Row(id: connector.id, name: connector.command.path, summary: "Could not ask it: \(error.message)", license: "", installed: false))
                        }
                    }
                    let (rows, more) = try page.page(of: all, "face models")
                    let next = macInternals.readFacesNext(openModelInstalled: FaceModel.catalog.contains(where: \.isInstalled), connectors: connectors)
                    printList("pool.people.models/1", rows, totalCount: all.count, next: next, more: more, format: format, id: \.id) {
                        for row in rows {
                            print("\(row.id.padding(toLength: 10, withPad: " ", startingAt: 0))\((row.installed ? "installed" : "not installed").padding(toLength: 15, withPad: " ", startingAt: 0))\(row.name)\n    \(row.summary)")
                        }
                    }
                }
            }
        }

        struct Install: AsyncParsableCommand, Writes {
            static let configuration = CommandConfiguration(abstract: "Download an open face model from its authors and convert it on this Mac, or have a face model the settings name install itself.")

            @Argument(help: "sface or auraface, or a face model the settings file names (`pool people models` lists it).") var id: String
            @Flag(help: "8-bit weights: a quarter of the size, a little less exact.") var small = false
            @Flag(help: "The person accepts the licence of the face model the settings name; only they add it.") var acceptLicense = false
            @OptionGroup var output: DocumentOptions

            func run() async throws {
                let format = output.resolved
                try await runCommand(format: format) { [id, small, acceptLicense] () throws(PoolError) in
                    if let connector = try macInternals.faceConnectors().first(where: { $0.id == id.lowercased() }) {
                        guard !small else { throw .query(.invalidArgument("--small only applies to open face models converted on this Mac.")) }
                        let session = try connector.start()
                        defer { session.close() }
                        let hello = session.hello
                        guard acceptLicense else { throw .people(.licenseNotAccepted(connector.id, license: hello.license, url: hello.licenseURL)) }
                        let name = Output.terminalSafe(hello.name)
                        try await session.install { Progress.line("installing \(name): \(Int(($0 * 100).rounded()))%") }
                        Progress.finish()
                        printDone("Installed \(name).", format: format, next: [
                            Next("pool index --people --face-model \(Argv.quoted(connector.id))", why: "Reads faces with it; takes minutes, so ask the person first."),
                        ])
                        return
                    }
                    guard !acceptLicense else { throw .query(.invalidArgument("--accept-license is for a face model the settings file names; the open models are Apache 2.0.")) }
                    let model = try FaceModel.named(id)
                    let converter = Bundle.module.url(forResource: "Converters", withExtension: nil)?.appending(path: "faces.py")
                    try await model.install(converter: converter.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }, palettized: small) { Progress.line($0) }
                    Progress.finish()
                    printDone("Installed \(model.name).", format: format, next: [
                        Next("pool index --people --face-model \(model.id)", why: "Reads faces with it; takes minutes, so ask the person first."),
                    ])
                }
            }
        }

        struct Remove: AsyncParsableCommand, Writes {
            static let configuration = CommandConfiguration(abstract: "Delete an installed face model's files, or have a face model the settings name delete its own.")

            @Argument(help: "sface or auraface, or a face model the settings file names, which deletes its own files.") var id: String
            @OptionGroup var output: DocumentOptions

            func run() async throws {
                let format = output.resolved
                try await runCommand(format: format) { [id] () throws(PoolError) in
                    if let connector = try macInternals.faceConnectors().first(where: { $0.id == id.lowercased() }) {
                        let session = try connector.start()
                        defer { session.close() }
                        try await session.remove()
                        // The folder pool made for it goes once the program has emptied it.
                        if (try? FileManager.default.contentsOfDirectory(atPath: connector.directory.path))?.isEmpty == true {
                            try? FileManager.default.removeItem(at: connector.directory)
                        }
                        printDone("Removed what \(Output.terminalSafe(session.hello.name)) installed.", format: format)
                        return
                    }
                    let model = try FaceModel.named(id)
                    try model.uninstall()
                    printDone("Removed \(model.name).", format: format)
                }
            }
        }
    }

    struct Score: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Score groupings against faces whose person is already known. Counts and scores only.",
            shouldDisplay: false,
        )

        @Option(help: "Neighbour similarities to try, comma separated; the tuned one when left out.") var link: String?
        @Option(help: "How close to its group's centre every face must be; the tuned value when left out.") var accept: Float?
        @Option(help: "Centre similarity at which groups merge; the same as each link when left out.") var merge: Float?
        @Option(help: "How close to a group's centre a weaker face must be to join it; 2 lets none join.") var attach: Float?
        @Option(help: "How much further the next group's centre must be for a weaker face to join.") var attachMargin: Float?
        @Option(help: "Neighbours a core face needs.") var minNeighbours: Int?
        @Option(help: "Share of its best-connected neighbour's neighbours a core face needs.") var density: Float?
        @Option(help: "Smallest face, in pixels, that takes part.") var minPixels: Int?
        @Option(help: "Lowest capture quality that takes part.") var minQuality: Double?
        @Option(help: "Lowest sharpness that takes part.") var minSharpness: Double?
        @Option(help: "faces (named in Photos, by where they are), photos (one named person, one face) or folders (a labelled folder sample).") var truth = "faces"
        @Option(help: "Which face model's vectors to group.") var faceModel: String?

        func run() async throws {
            try await runCommand(format: .json) { [link, accept, merge, attach, attachMargin, minNeighbours, density, minPixels, minQuality, minSharpness, truth, faceModel] () throws(PoolError) in
                guard let truth = PeopleScore.Truth(rawValue: truth) else { throw .query(.invalidArgument("--truth is faces, photos or folders.")) }
                let (store, _) = try makeStore()
                let source = faceModel.map(macInternals.faceSource(forModel:))
                let tuned = FaceGrouping.Options.tuned(for: source ?? FaceEmbedders.appleSourceID)
                var gate = FaceGate()
                if let minPixels { gate.minimumPixels = minPixels }
                if let minQuality { gate.minimumQuality = minQuality }
                if let minSharpness { gate.minimumSharpness = minSharpness }
                let links = try (link ?? "\(tuned.link)").split(separator: ",").map { text throws(PoolError) -> Float in
                    guard let value = Float(text) else { throw .query(.invalidArgument("--link takes numbers, e.g. 0.75,0.8")) }
                    return value
                }
                let settings = links.map { link in
                    FaceGrouping.Options(
                        link: link, minimumNeighbours: minNeighbours ?? tuned.minimumNeighbours, density: density ?? tuned.density, accept: accept ?? tuned.accept, merge: merge ?? tuned.merge,
                        attach: attach ?? tuned.attach, attachMargin: attachMargin ?? tuned.attachMargin)
                }
                print(Output.list("pool.people.score/1", try PeopleScore.runs(store: store, source: source, settings: settings, gate: gate, truth: truth)))
            }
        }
    }
}

private func desk() throws(PoolError) -> PeopleDesk {
    PeopleDesk(store: try makeStore().0)
}

private func finish(_ outcome: PeopleDesk.Outcome, format: Format) {
    printDone(outcome.message, format: format, next: outcome.next)
}
