import ArgumentParser
import Darwin
import Foundation
@_spi(PoolCLI) import PoolCLICore
@_spi(PoolCLI) import PoolIndexSQLite

// MARK: - doctor

struct DoctorCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check Photos access, the model, the index and the background service, with the fix for each.",
    )

    @OptionGroup var page: PageOptions
    @OptionGroup var output: OutputOptions

    /// One check, as a listing's item: `ids` prints the names.
    struct Check: Encodable {
        enum Status: String, Encodable { case ok, warn, fail }

        let name: String
        let status: Status
        let detail: String
        let next: Next?
    }

    func run() async throws {
        let format = output.resolved
        try await runCommand(format: format) { [page] () throws(PoolError) in
            let all = Self.checks()
            let healthy = !all.contains { $0.status == .fail }
            struct Report: Encodable { let healthy: Bool }
            let (checks, more) = try page.page(of: all, "checks")
            let next = all.compactMap(\.next).reduce(into: [Next]()) { if !$0.contains($1) { $0.append($1) } }
            printList("pool.doctor/1", checks, totalCount: all.count, extra: Report(healthy: healthy), next: next, more: more, format: format, id: \.name) {
                for check in checks {
                    let mark = switch check.status { case .ok: "ok  "; case .warn: "warn"; case .fail: "FAIL" }
                    print("\(mark)  \(check.name): \(check.detail)")
                    // On stderr with its explanation, as every table's next steps are: stdout holds the checks alone.
                    if let next = check.next { printNext([next]) }
                }
            }
        }
    }

    /// A complete index starts with its photo count (the end-to-end script reads it); an empty one is
    /// no index yet, and photos no lane could read are named with the way to try them again.
    static func indexCheck(_ progress: IndexProgress) -> Check {
        guard progress.total > 0 else {
            return Check(
                name: "index", status: .warn, detail: "0 photos: nothing is indexed yet",
                next: Next("pool index", why: "Reads the sources and embeds every photo; the first pass downloads the search model."))
        }
        guard progress.isComplete else {
            return Check(
                name: "index", status: .warn, detail: "\(progress.embedded) of \(progress.total) indexed; search needs --partial until done",
                next: Next("pool status", why: "Shows indexing progress."))
        }
        guard progress.failed > 0 else {
            return Check(name: "index", status: .ok, detail: "\(progress.embedded) photos, \(progress.located) with a location", next: nil)
        }
        return Check(
            name: "index", status: .ok,
            detail: "\(progress.embedded) photos, \(progress.located) with a location; \(progress.failed) could not be read",
            next: Next("pool index --retry-failures", why: "Tries the photos no pass could read once more."))
    }

    /// The model, the index and what it holds, once the settings they are read through can be read.
    private static func libraryChecks(access: PhotoLibrarySource.Access, fullDiskAccess: Next) -> [Check] {
        var checks = [Check]()
        do throws(PoolError) {
            let model = try SearchModel.active
            checks.append(model.isInstalled
                ? Check(name: "model", status: .ok, detail: "\(model.name) installed and active", next: nil)
                : Check(name: "model", status: .fail, detail: "\(model.name) is active but not installed", next: PoolError.model(.notInstalled(model.id)).next.first))
        } catch {
            checks.append(Check(
                name: "settings", status: .fail, detail: error.message,
                next: Next("pool config unset search.model", why: "Goes back to the default model; \(PoolSettings.url.path) holds the settings.")))
        }

        do throws(PoolError) {
            let (store, _) = try makeStore()
            let progress = try fromIndex { () throws(IndexError) in try store.progress() }
            let frames = try fromIndex { () throws(IndexError) in try store.frameProgress() }
            let creators = try fromIndex { () throws(IndexError) in try store.creatorProgress() }
            checks.append(Self.indexCheck(progress))
            let people = try PeopleDesk(store: store).list()
            let faces = try fromIndex { () throws(IndexError) in try store.faceProgress() }
            // Without Photos access, this read shows the Photos prompt and waits on its answer.
            let unreadable = access == .authorized && !macInternals.photoLibrary().readsNamedPeople
            // Faces read here need no Full Disk Access; only the names Photos already has do.
            let grouped = faces.photosRead == 0
                ? "no photo read for faces yet (`pool index --people`)" : "\(faces.faces) faces read in \(faces.photosRead) photos, \(faces.groups) groups"
            if people.isEmpty, unreadable {
                checks.append(Check(
                    name: "people", status: .warn, detail: "the people named in Photos are missing because `pool` cannot read them; Full Disk Access for `pool` usually fixes this. \(grouped)",
                    next: fullDiskAccess))
            } else if people.isEmpty {
                checks.append(Check(name: "people", status: .warn, detail: "nobody has a name yet; \(grouped)", next: faces.photosRead == 0 ? PeopleDesk.findFaces : PeopleDesk.unnamedGroups))
            } else {
                checks.append(Check(
                    name: "people", status: .ok, detail: "\(people.count) people in \(people.reduce(0) { $0 + $1.photos }) photos; \(grouped)",
                    next: faces.photosRead == 0 ? PeopleDesk.findFaces : nil))
            }
            checks.append(Check(
                name: "places", status: .ok,
                detail: Places.isInstalled
                    ? "installed (\(Places.version)). \(Places.credit)"
                    : "not installed; optional: `pool places install` adds --place and place names (about \(Places.megabytes) MB)",
                next: nil,
            ))
            checks.append(Check(
                name: "jobs", status: .ok,
                detail: "\(frames.indexed) of \(frames.videos) videos analyzed; creator app read for \(creators.read) photos; text read in \(try fromIndex { () throws(IndexError) in try store.textProgress() }.read); \(try fromIndex { () throws(IndexError) in try store.descriptionCount() }) described",
                next: nil,
            ))
        } catch {
            checks.append(Check(name: "index", status: .fail, detail: [error.message, error.hint].compactMap { $0 }.joined(separator: " "), next: error.next.first))
        }
        return checks
    }

    static func checks() -> [Check] {
        var checks = [Check]()
        let running = runningProgram.resolvingSymlinksInPath().path
        // System Settings lists the app pool is the executable of; a build run outside one has only its path.
        let grantee = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL.resolvingSymlinksInPath().path : running
        let version = ToolVersion.current.map { "pool \($0) at " } ?? ""
        // The app sits under a folder Finder hides, so the picker behind + needs the path typed.
        let fullDiskAccess = Next(
            #"open "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles""#,
            why: "Opens Full Disk Access in System Settings. The person at the Mac clicks +, presses Cmd-Shift-G and pastes \(grantee).")
        checks.append(InstalledCopy.isPlaced(runningProgram)
            ? Check(name: "binary", status: .ok, detail: version + running, next: nil)
            : Check(name: "binary", status: .warn,
                    detail: "\(version)\(running) is not the installed copy; macOS keeps a separate Photos grant for each path, so install pool with its installer, `install.sh`, which also places a build of your own (`POOL_INSTALL_FROM`)",
                    next: nil))

        let access = PhotoLibrarySource.access
        // Each state has its own way out; a restricted Mac has none the person can take.
        let refusal: PoolError? = switch access {
        case .authorized: nil
        case .notDetermined: .access(.notDetermined)
        case .denied: .access(.denied)
        case .limited: .access(.limited)
        case .restricted: .access(.restricted)
        }
        if let refusal {
            checks.append(Check(
                name: "photos", status: access == .notDetermined ? .warn : .fail,
                detail: ["access is \(access.rawValue)", refusal.hint].compactMap(\.self).joined(separator: ": "), next: refusal.next.first))
        } else {
            checks.append(Check(name: "photos", status: .ok, detail: "full access", next: nil))
        }

        if access == .authorized, !macInternals.photoLibrary().readsCopiesFromDisk {
            checks.append(Check(
                name: "library files", status: .warn,
                detail: "`pool` cannot use its faster way of loading photos, so indexing waits whenever Photos is busy; Full Disk Access for `pool` usually fixes this",
                next: fullDiskAccess))
        }

        do throws(PoolError) {
            _ = try PoolSettings.load()
            checks += Self.libraryChecks(access: access, fullDiskAccess: fullDiskAccess)
        } catch {
            // The model and the index are read through the settings, so they would only fail again with this.
            checks.append(Check(name: "settings", status: .fail, detail: error.message, next: error.next.first))
        }

        let pid = IndexLock.holder(for: PhotoStore.defaultURL)
        let serviceInstalled = FileManager.default.fileExists(atPath: ServiceCommand.plist.path)
        switch (serviceInstalled, serviceInstalled ? ServiceCommand.state : .notLoaded) {
        case (true, .running):
            checks.append(Check(name: "service", status: .ok, detail: "\(ServiceCommand.label) running" + (pid.map { ", indexing now (pid \($0))" } ?? ", idle"), next: nil))
        case (true, .stopped):
            checks.append(Check(name: "service", status: .warn, detail: "installed but stopped; the log says why (\(ServiceCommand.log.path))",
                                next: Next("pool service install", why: "Starts the background indexer again.")))
        case (true, .notLoaded):
            checks.append(Check(name: "service", status: .warn, detail: "installed but not loaded",
                                next: Next("pool service install", why: "Keeps the index current in the background.")))
        case (false, _):
            checks.append(Check(name: "service", status: .warn, detail: "not installed; new photos wait for the next `pool index`",
                                next: Next("pool service install", why: "Keeps the index current in the background.")))
        }

        let folder = PhotoStore.defaultURL.deletingLastPathComponent()
        if let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage {
            let gigabytes = Double(free) / 1_000_000_000
            checks.append(Check(name: "disk", status: gigabytes < 2 ? .warn : .ok, detail: String(format: "%.0f GB free", gigabytes), next: nil))
        }
        // Said here because doctor is what people and agents run first: usage counts are never a surprise.
        checks.append(Check(
            name: "telemetry", status: .ok,
            detail: RunRecord.off.map { "off: \($0.sentence)" } ?? "on: anonymous usage counts go to \(Telemetry.endpoint.host() ?? "pool.day"); `pool telemetry disable` or DO_NOT_TRACK=1 turns them off",
            next: nil))
        return checks
    }
}

// MARK: - commands

struct CommandsCommand: ParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "commands",
        abstract: CommandCatalog.abstract,
    )

    @OptionGroup var output: DocumentOptions

    @Flag(help: "Every command on one line with its options, whether it writes or can upload, the shared filters once, and each error's exit code: \(CommandCatalog.summarySize) instead of \(CommandCatalog.fullSize).")
    var summary = false

    struct ErrorInfo: Encodable {
        let code: String
        let exitCode: Int32
        let retrySafe: Bool
        let hint: String?
    }

    func run() throws {
        guard let command = Pool.description(of: Pool.self)?["command"] else {
            throw ExitCode.failure
        }
        if output.resolved == .table {
            for case .object(let sub) in (command["subcommands"]?.array ?? [JSONValue]()) where sub["shouldDisplay"] != .bool(false) {
                let name = sub["commandName"]?.string ?? ""
                print(name.padding(toLength: 12, withPad: " ", startingAt: 0) + (sub["abstract"]?.string ?? ""))
            }
            return
        }
        var seen = Set<String>()
        let errors = PoolError.catalog.compactMap { error -> ErrorInfo? in
            guard seen.insert(error.code).inserted else { return nil }
            return ErrorInfo(code: error.code, exitCode: error.exitCode, retrySafe: error.isRetrySafe, hint: error.hint)
        }
        if summary {
            print(Output.envelope("pool.commands.summary/1", CommandCatalog.summary(of: command, writing: Pool.writing), next: [
                Next("pool skill", why: "How to use pool well: the flow, the filters, and what never to wait for."),
                Next("pool search --help", why: "One command's options with their help text; every command takes --help."),
            ]))
            return
        }
        struct Catalog: Encodable { let tool: JSONValue; let errors: [ErrorInfo]; let rules: [String] }
        print(Output.envelope("pool.commands/1", Catalog(tool: command, errors: errors, rules: CommandCatalog.rules), next: [
            Next("pool skill", why: "How to use pool well: the flow, the filters, and what never to wait for."),
        ]))
    }
}

// MARK: - skill

struct SkillCommand: ParsableCommand, NeedsNoPrivacyGrant {
    static let configuration = CommandConfiguration(
        commandName: "skill",
        abstract: "Print the guide agents follow to use pool (SKILL.md), matching this version.",
    )

    func run() throws {
        guard let url = Bundle.module.url(forResource: "SKILL", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            printError("error: SKILL.md is missing from this install\n")
            throw ExitCode.failure
        }
        print(text, terminator: "")
    }
}
