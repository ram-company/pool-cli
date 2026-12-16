import ArgumentParser
import Darwin
import Foundation
import PoolCLICore

struct DescribersCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "describers",
        abstract: "Vision models that describe photos in words for `pool index --describe`.",
    )

    @OptionGroup var list: ListWord
    @OptionGroup var page: PageOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, page] () throws(PoolError) in
            try list.check("pool describers")
            struct Row: Encodable { let id: String; let name: String; let summary: String; let uploadsPhotos: Bool; let active: Bool }
            let config = try PoolSettings.load()
            let chosen = config.describe?.describer ?? Describer.apple.id
            let all = Describer.all(config: config).map {
                Row(id: $0.id, name: $0.name, summary: $0.summary, uploadsPhotos: $0.uploadsPhotos(config: config), active: $0.id == chosen)
            }
            let (rows, more) = try page.page(of: all, "describers")
            printList("pool.describers/1", rows, totalCount: all.count, more: more, format: format, id: \.id) {
                for row in rows {
                    print("\(row.active ? "*" : " ") \(Output.terminalSafe(row.id).padding(toLength: 22, withPad: " ", startingAt: 0)) \(Output.terminalSafe(row.name))\n    \(Output.terminalSafe(row.summary))")
                }
            }
        }
    }
}

/// The decider named, or the config's, or Clef-flash on this Mac. A remote one needs the person's agreement.
func decisionClient(_ id: String?, acceptUpload: Bool) throws(PoolError) -> DecisionClient {
    let config = try PoolSettings.load()
    let decider = try Deciders.named(id ?? config.verify?.decider ?? "clef-local", config: config)
    let client = try DecisionClient(decider: decider, config: config)
    if client.provider.isRemote, !acceptUpload { throw .model(.uploadNotAccepted(decider.id, host: client.provider.baseURL.host())) }
    return client
}

struct KeysCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "keys",
        abstract: "API keys for providers, kept in a file only you can read.",
        subcommands: [List.self, Set.self, Remove.self],
        defaultSubcommand: List.self,
    )

    struct List: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Which providers have a key, and where it comes from (never the key).")
        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [page] () throws(PoolError) in
                struct Row: Encodable { let provider: String; let origin: Keys.Origin?; let environment: [String] }
                let all = try Provider.all(config: try PoolSettings.load()).filter { $0.auth != .none }
                    .map { provider throws(PoolError) in Row(provider: provider.id, origin: try Keys.origin(of: provider), environment: provider.environment) }
                let (rows, more) = try page.page(of: all, "providers")
                printList("pool.keys/1", rows, totalCount: all.count, more: more, format: format, id: \.provider) {
                    for row in rows { print("\(Output.terminalSafe(row.provider).padding(toLength: 14, withPad: " ", startingAt: 0)) \(row.origin.map { "set (\($0.rawValue))" } ?? "not set")") }
                }
            }
        }
    }

    struct Set: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Store a provider's key, read from stdin: `pbpaste | pool keys set gemini`.")
        @Argument(help: "A provider id from `pool providers`.") var provider: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [provider] () throws(PoolError) in
                let provider = try Provider.named(provider.lowercased(), config: try PoolSettings.load())
                guard isatty(STDIN_FILENO) == 0 else {
                    throw .query(.invalidArgument("Pipe the key in, so it never lands in shell history: `pbpaste | pool keys set \(provider.id)`."))
                }
                let key = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                // The read does not end on a stop: a key piped in after it is not saved.
                guard !Task.isCancelled else { throw .cancelled }
                try Keys.set(key, for: provider)
                printDone("Stored the \(provider.id) key for \(provider.baseURL.host() ?? "its address") in \(Keys.url.path).", format: format)
            }
        }
    }

    struct Remove: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Delete a provider's stored key.")
        @Argument(help: "A provider id from `pool providers`.") var provider: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [provider] () throws(PoolError) in
                let removed = try Keys.remove(try Provider.named(provider.lowercased(), config: try PoolSettings.load()))
                printDone(removed ? "Removed the \(provider.lowercased()) key." : "No \(provider.lowercased()) key was stored; nothing changed.", format: format)
            }
        }
    }
}

struct ConfigCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "The settings file: which model, providers and deciders pool uses.",
        discussion: "One JSON file holds the choices; keys stay in their own file and data stays in Application Support. A flag on a command wins over the file.",
        subcommands: [Show.self, Path.self, Get.self, Set.self, Unset.self],
        defaultSubcommand: Show.self,
    )

    struct Path: ParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Where the settings file is.")
        func run() { print(PoolSettings.url.path) }
    }

    struct Show: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Every setting in effect and where it comes from.")
        @OptionGroup var page: PageOptions
        @OptionGroup var output: OutputOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [page] () throws(PoolError) in
                let config = try PoolSettings.load()
                struct Row: Encodable { let key: String; let value: String; let origin: String }
                func row(_ key: String, default fallback: String) throws(PoolError) -> Row {
                    let set = try config.value(for: key)
                    return Row(key: key, value: set ?? fallback, origin: set == nil ? "default" : "config")
                }
                var all = [
                    try row("search.model", default: SearchModel.siglip2.id), try row("search.encoders", default: "3"),
                    try row("describe.describer", default: Describer.apple.id), try row("verify.decider", default: "clef-local"),
                    try row("service.power", default: "pause-on-low-power"),
                ]
                for entry in config.providers ?? [] {
                    for field in ["kind", "baseURL", "auth", "accountID"] {
                        if let value = try config.value(for: "providers.\(entry.id).\(field)") {
                            all.append(Row(key: "providers.\(entry.id).\(field)", value: value, origin: "config"))
                        }
                    }
                }
                let (rows, more) = try page.page(of: all, "settings")
                struct File: Encodable { let path: String }
                printList("pool.config/1", rows, totalCount: all.count, extra: File(path: PoolSettings.url.path), more: more, format: format, id: \.key) {
                    print(PoolSettings.url.path)
                    for row in rows { print("\(row.key.padding(toLength: 34, withPad: " ", startingAt: 0)) \(Output.terminalSafe(row.value))  (\(row.origin))") }
                }
            }
        }
    }

    struct Get: AsyncParsableCommand, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "One setting's value in the file; nothing when it is unset.")
        @Argument(help: "For example search.model or providers.cloudflare.accountID.") var key: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [key] () throws(PoolError) in
                let value = try PoolSettings.load().value(for: key)
                if format == .table {
                    if let value { print(value) }
                } else {
                    struct Setting: Encodable { let key: String; let value: String? }
                    print(Output.envelope("pool.config.value/1", Setting(key: key, value: value)))
                }
            }
        }
    }

    struct Set: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Set one setting, checked before it is written.")
        @Argument(help: "For example search.model or providers.cloudflare.accountID.") var key: String
        @Argument var value: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [key, value] () throws(PoolError) in
                var config = try PoolSettings.load()
                try config.set(key, to: value)
                try config.save()
                // The service resolved its model when it started, as `pool models use` knows.
                if key == "search.model" { ServiceCommand.restartIfLoaded() }
                printDone("\(key) = \(value)", format: format)
            }
        }
    }

    struct Unset: AsyncParsableCommand, Writes, NeedsNoPrivacyGrant {
        static let configuration = CommandConfiguration(abstract: "Go back to the default for one setting.")
        @Argument var key: String

        @OptionGroup var output: DocumentOptions

        func run() async throws {
            let format = output.resolved
            try await runCommand(format: format) { [key] () throws(PoolError) in
                var config = try PoolSettings.load()
                try config.set(key, to: nil)
                try config.save()
                if key == "search.model" { ServiceCommand.restartIfLoaded() }
                printDone("\(key) is back to its default.", format: format)
            }
        }
    }
}

struct ProvidersCommand: AsyncParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "providers",
        abstract: "Where models run: the built-in providers and the ones in the settings file.",
        discussion: "A provider is an address, a wire format and how its key is sent. Change a built-in one's address (a proxy) or add one with `pool config set providers.<id>.kind` and `.baseURL`; store its key with `pool keys set <id>`.",
    )

    @OptionGroup var list: ListWord
    @OptionGroup var page: PageOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, page] () throws(PoolError) in
            try list.check("pool providers")
            struct Row: Encodable { let id: String; let kind: String; let baseURL: URL; let does: [Provider.Capability]; let uploadsPhotos: Bool; let key: String }
            let all = try Provider.all(config: try PoolSettings.load()).map { provider throws(PoolError) in
                Row(id: provider.id, kind: provider.kind.rawValue, baseURL: provider.baseURL, does: provider.capabilities, uploadsPhotos: provider.isRemote,
                    key: provider.auth == .none ? "not needed" : try Keys.origin(of: provider).map { "set (\($0.rawValue))" } ?? "not set")
            }
            let (rows, more) = try page.page(of: all, "providers")
            printList("pool.providers/1", rows, totalCount: all.count, more: more, format: format, id: \.id) {
                for row in rows {
                    print("\(Output.terminalSafe(row.id).padding(toLength: 12, withPad: " ", startingAt: 0)) \(Output.terminalSafe(row.baseURL.absoluteString))")
                    print("    \(row.does.map(\.rawValue).joined(separator: ", ")); key \(row.key)\(row.uploadsPhotos ? "; photos sent to it leave this Mac" : "")")
                }
            }
        }
    }
}

struct DecidersCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "deciders",
        abstract: "Decision models that judge and label photos, for `--verify` and `pool label`.",
    )

    @OptionGroup var list: ListWord
    @OptionGroup var page: PageOptions
    @OptionGroup var output: OutputOptions

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [list, page] () throws(PoolError) in
            try list.check("pool deciders")
            let config = try PoolSettings.load()
            struct Row: Encodable { let id: String; let provider: String; let model: String; let uploadsPhotos: Bool; let active: Bool }
            let chosen = config.verify?.decider ?? "clef-local"
            let all = try Deciders.all(config: config).map { decider throws(PoolError) in
                Row(id: decider.id, provider: decider.provider, model: decider.model,
                    uploadsPhotos: try Provider.named(decider.provider, config: config).isRemote, active: decider.id == chosen)
            }
            let (rows, more) = try page.page(of: all, "deciders")
            printList("pool.deciders/1", rows, totalCount: all.count, more: more, format: format, id: \.id) {
                for row in rows {
                    print("\(row.active ? "*" : " ") \(Output.terminalSafe(row.id).padding(toLength: 12, withPad: " ", startingAt: 0)) \(Output.terminalSafe(row.model)) on \(Output.terminalSafe(row.provider))\(row.uploadsPhotos ? " (uploads photos)" : "")")
                }
            }
        }
    }
}
