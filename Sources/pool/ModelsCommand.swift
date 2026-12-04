import ArgumentParser
import AsyncAlgorithms
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolModelsCoreML
@_spi(PoolCLI) import PoolIndexSQLite

struct ModelsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "models",
        abstract: "List, install and switch search models: SigLIP 2 by default, others optional.",
        discussion: """
            The optional models' licences (research or non-commercial use) forbid Pool from shipping them, so \
            installing one downloads the author's weights from Hugging Face and converts them on this Mac with uv. \
            Each model keeps its own vectors in the index: switching back is instant, a new model indexes from scratch.
            """,
        subcommands: [List.self, Install.self, Add.self, Use.self, Check.self, Remove.self, TimeText.self],
        defaultSubcommand: List.self,
    )

    struct Row: Encodable {
        let id: String, name: String, summary: String, license: String, licenseURL: URL?
        /// "this Mac", or the provider every photo is uploaded to.
        let runs: String
        let uploadsPhotos: Bool
        let installed: Bool, active: Bool
        /// Photos that have a vector from this model.
        let photos: Int
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Every model, which are installed, and which is active.")
        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [page] () throws(PoolError) in
                let (store, _) = try makeStore()
                let active = try SearchModel.active
                let (models, more) = try page.page(of: SearchModel.all, "models")
                let rows = try models.map { model throws(PoolError) in
                    Row(id: model.id, name: model.name, summary: model.summary, license: model.license, licenseURL: model.licenseURL,
                        runs: model.remote?.provider ?? "this Mac", uploadsPhotos: model.remote != nil, installed: model.isInstalled, active: model == active, photos: try fromIndex { () throws(IndexError) in try store.vectorCount(signature: model.signature) })
                }
                // No next: switching models, installing one and indexing with one are all the person's call.
                printList("pool.models/1", rows, totalCount: SearchModel.all.count, more: more, format: format, id: \.id) {
                    let width = rows.map(\.id.count).max() ?? 0
                    for row in rows {
                        let mark = row.active ? "*" : " "
                        let state = row.installed ? "installed, \(row.photos) indexed" : "not installed"
                        print("\(mark) \(row.id.padding(toLength: width, withPad: " ", startingAt: 0)) \(Output.terminalSafe(row.name)) (\(state))")
                        let place = row.uploadsPhotos ? "Uploads photos to \(row.runs)." : "Runs on this Mac."
                        print("    \(Output.terminalSafe(row.summary)) \(place) Licence: \(Output.terminalSafe(row.license))")
                    }
                }
            }
        }
    }

    struct Install: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Install a model (SigLIP 2 when none is named).")

        @Argument(help: "The model's id from `pool models`.")
        var id = SearchModel.siglip2.id

        @Flag(help: "Accept the model's licence (shown by `pool models`); required for optional local models.")
        var acceptLicense = false

        @Flag(help: "Agree that a remote model uploads every photo it indexes, and each search's text, to its provider.")
        var acceptUpload = false

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [id, acceptLicense, acceptUpload] () throws(PoolError) in
                let model = try SearchModel.named(id)
                var script: URL?
                var agreed: Provider?
                switch model.runtime {
                case .app:
                    try await installModels()
                    _ = try await installPhotoHead()
                    return printDone(model.directory.path, format: format)
                case .folder:
                    return printDone(model.directory.path, format: format)
                case .converted(let name):
                    guard acceptLicense else { throw .model(.licenseNotAccepted(model.id)) }
                    script = Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Converters")
                    printError("Converting \(model.name) on this Mac (several minutes; downloads about 2 to 4 GB once)\n")
                case .external:
                    guard let remote = model.remote else { throw .model(.unknown(model.id)) }
                    let provider = try Provider.named(remote.provider, config: try PoolSettings.load())
                    guard acceptUpload else { throw .model(.uploadNotAccepted(model.id, host: provider.baseURL.host())) }
                    _ = try provider.key()
                    agreed = provider
                }
                try await model.install(converter: script, uploadingTo: agreed, freshQuery: { units, folder throws(PoolError) in
                    try await TimeText.inNewProcess(id: model.id, units: units, folder: folder)
                }, progress: { line in
                    printError("  \(Output.terminalSafe(line))\n")
                })
                if let remote = model.remote {
                    let (store, _) = try makeStore()
                    let total = try fromIndex { () throws(IndexError) in try store.progress() }.total
                    printDone(
                        "\(model.name) is ready. Indexing all \(total) photos uploads them to \(remote.provider): about $\(String(format: "%.2f", Double(total) * remote.dollarsPerImage)) at list price.",
                        format: format, next: [Next("pool models use \(model.id)", why: "Makes it the model search and indexing use.")])
                } else {
                    printDone(model.directory.path, format: format, next: [Next("pool models use \(model.id)", why: "Makes it the model search and indexing use.")])
                }
            }
        }
    }

    struct Add: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(
            abstract: "Add your own model from a folder of Core ML files.",
            discussion: """
                The folder holds pool-model.json (the manifest: input size, batch, dimension, tokenizer), image and text \
                models as .mlpackage or .mlmodelc, and the tokenizer files the manifest names; .docs/models.md in pool's source describes the layout. \
                The folder is copied, checked against parity.json when it has one, and timed on this Mac's engines.
                """,
        )

        @Argument(help: "The folder with pool-model.json.")
        var folder: String

        @Option(help: "The id to list it under; the manifest's id when left out.")
        var id: String?

        @Flag(help: "Swap the files of a model already added under this id; its photos are indexed again.")
        var replace = false

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [folder, id, replace] () throws(PoolError) in
                let source = URL(filePath: (folder as NSString).expandingTildeInPath)
                // Refuses a newer index before the slow staging, not only at the vector cleanup.
                if replace { try fromIndex { () throws(IndexError) in try PhotoStore.requireKnownVersion() } }
                let model = try await SearchModel.add(folder: source, id: id, replace: replace, freshQuery: { units, folder throws(PoolError) in
                    try await TimeText.inNewProcess(id: id ?? "-", units: units, folder: folder)
                }, progress: { line in
                    printError("  \(Output.terminalSafe(line))\n")
                })
                if replace { ServiceCommand.restartIfLoaded() }
                printDone(model.directory.path, format: format, next: [Next("pool models use \(model.id)", why: "Makes it the model search and indexing use.")])
            }
        }
    }

    struct Use: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Make a model the one search and indexing use; the background service restarts on it.")

        @Argument(help: "The model's id from `pool models`.")
        var id: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [id] () throws(PoolError) in
                let model = try SearchModel.named(id)
                guard model.isInstalled else { throw .model(.notInstalled(model.id)) }
                try model.makeActive()
                ServiceCommand.restartIfLoaded()
                let (store, _) = try makeStore()
                let progress = try fromIndex { () throws(IndexError) in try store.progress() }
                printDone(
                    "\(model.name) is active: \(progress.embedded) of \(progress.total) photos indexed with it.", format: format,
                    next: progress.isComplete ? [] : [Next("pool index", why: "Indexes the rest with \(model.name); search with --partial meanwhile.")])
            }
        }
    }

    struct Check: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Check a converted model against the original, and measure which engines run it fastest on this Mac.")

        @Argument(help: "The model's id from `pool models`.")
        var id: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [id] () throws(PoolError) in
                let model = try SearchModel.named(id)
                let check = try await model.selfCheck()
                let engines = try await model.calibrate(freshQuery: { units throws(PoolError) in
                    try await TimeText.inNewProcess(id: model.id, units: units, folder: nil)
                }, progress: { Progress.line($0) })
                Progress.finish()
                if format == .table {
                    print("\(check.passes ? "ok" : "FAIL"): tokens \(check.tokensMatch ? "match" : "differ"), text cosine \(check.textCosine), photo cosine \(check.imageCosine.map { "\($0)" } ?? "unchecked")")
                    print("fastest here: text on \(engines.text.name); photos on \(engines.image.map(\.name).joined(separator: ", then "))")
                } else {
                    struct Data: Encodable { let check: ConvertedModel.SelfCheck; let engines: ConvertedModel.Engines }
                    print(Output.envelope("pool.models.check/1", Data(check: check, engines: engines)))
                }
            }
        }
    }

    /// Run by install and check in a new process each time, so the time is what a search pays.
    struct TimeText: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "time-text", shouldDisplay: false)

        @Argument var id: String
        @Option var units: String
        @Option var folder: String?

        func run() async throws {
            try await runCommand(format: .json) { [id, units, folder] () throws(PoolError) in
                guard let units = ComputeUnits(rawValue: units) else { throw .query(.invalidArgument("Unknown units \(units).")) }
                if let folder {
                    print(try await SearchModel.timeTextQuery(on: units, folder: URL(filePath: folder)))
                } else {
                    print(try await SearchModel.named(id).timeTextQuery(on: units))
                }
            }
        }

        static func inNewProcess(id: String, units: ComputeUnits, folder: URL?) async throws(PoolError) -> Double {
            guard let executable = Bundle.main.executableURL else { throw .io("pool cannot find its own executable") }
            let result = try await Subprocess.run(
                executable, ["models", "time-text", id, "--units", units.rawValue] + (folder.map { ["--folder", $0.path] } ?? []))
            guard result.status == 0,
                  let seconds = Double(String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw .model(.loadFailed("timing \(id)'s text model on \(units.name) failed"))
            }
            return seconds
        }
    }

    struct Remove: AsyncParsableCommand, Writes {
        static let configuration = CommandConfiguration(abstract: "Delete an optional model's files and its vectors in the index.")

        @Argument(help: "The model's id from `pool models`.")
        var id: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [id] () throws(PoolError) in
                let model = try SearchModel.named(id)
                // Settings that cannot be read fail here, before anything is removed.
                let settings = try PoolSettings.load()
                try await model.uninstall(onWait: { pid in Progress.line("Waiting for the indexer (pid \(pid)) to finish its pass") })
                Progress.finish()
                // Read again after the removal, which may have waited while `pool models use` changed the choice.
                if ((try? PoolSettings.load()) ?? settings).search?.model == model.id { try SearchModel.siglip2.makeActive() }
                ServiceCommand.restartIfLoaded()
                printDone("Removed \(model.name); \(try SearchModel.active.name) is active.", format: format)
            }
        }
    }
}
