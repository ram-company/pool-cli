import ArgumentParser
import Foundation
@_spi(PoolCLI) @testable import pool
@_spi(PoolCLI) @testable import PoolCLICore
import Synchronization
import Testing

@Suite struct TelemetryTests {
    let folder: URL
    let file: URL

    init() throws {
        folder = temporaryURL("telemetry")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        file = folder.appending(path: Telemetry.fileName)
    }

    private func event(_ id: String, command: String = "search") -> Telemetry.Event {
        .init(
            id: id, time: Date(timeIntervalSince1970: 1_000), command: command, options: ["--limit"], outcome: "ok", exitCode: 0,
            milliseconds: 40, interactive: false, version: "1.0.0", system: "27.2", architecture: "arm64")
    }

    /// A collector that answers every request with `status` and keeps what it was sent.
    private final class Collector: Sendable {
        let bodies = Mutex<[Data]>([])
        let status: Int?

        init(_ status: Int?) { self.status = status }

        var send: Telemetry.Send {
            { request in
                self.bodies.withLock { $0.append(request.httpBody ?? Data()) }
                return self.status
            }
        }

        var ids: [[String]] {
            get throws {
                struct Body: Decodable {
                    struct Event: Decodable { let id: String }
                    let installID: String
                    let events: [Event]
                }
                return try bodies.withLock { try $0.map { try JSONDecoder().decode(Body.self, from: $0).events.map(\.id) } }
            }
        }
    }

    @Test func thePersonsWordTurnsItOffBeforeAnythingElse() {
        let on = PoolSettings()
        var off = PoolSettings()
        off.telemetry = .init(enabled: false)
        #expect(Telemetry.off(environment: [:], settings: on, installed: true) == nil)
        #expect(Telemetry.off(environment: ["DO_NOT_TRACK": "1"], settings: on, installed: true) == .doNotTrack)
        #expect(Telemetry.off(environment: ["DO_NOT_TRACK": "true"], settings: on, installed: true) == .doNotTrack)
        #expect(Telemetry.off(environment: ["DO_NOT_TRACK": "0"], settings: on, installed: true) == nil)
        #expect(Telemetry.off(environment: ["DO_NOT_TRACK": ""], settings: on, installed: true) == nil)
        #expect(Telemetry.off(environment: ["POOL_TELEMETRY": "off"], settings: on, installed: true) == .variable)
        #expect(Telemetry.off(environment: ["POOL_TELEMETRY": "1"], settings: on, installed: true) == nil)
        #expect(Telemetry.off(environment: [:], settings: off, installed: true) == .settings)
        // A settings file that cannot be read leaves the choice unknown, which is off.
        #expect(Telemetry.off(environment: [:], settings: nil, installed: true) == .settings)
        #expect(Telemetry.off(environment: ["CI": "true"], settings: on, installed: true) == .ci)
        #expect(Telemetry.off(environment: [:], settings: on, installed: false) == .notInstalled)
        #expect(Telemetry.off(environment: ["DO_NOT_TRACK": "1", "CI": "true"], settings: off, installed: false) == .doNotTrack)
    }

    @Test func optionsAreTheCommandsOwnNamesNeverValues() {
        let known = Telemetry.options(inDescription: SearchCommand._dumpHelp())
        #expect(known.isSuperset(of: ["--person", "--from", "--limit", "--near", "--no-screenshots", "--hybrid", "--no-hybrid", "--help"]))
        #expect(!known.contains("--version") && !known.contains("--read-text") && !known.contains("--yes"))
        let config = Telemetry.options(inDescription: ConfigCommand.Get._dumpHelp())
        #expect(config == ["--format", "--json", "--help"])
        let line = ["search", "a dog on a beach", "--person", "Anna", "--from=2025-01-01", "--limit", "5", "-n", "--near", "-33.9,151.2", "--", "--limit"]
        #expect(Telemetry.optionNames(in: line, known: known) == ["--from", "--limit", "--near", "--person"])
        // Some options take any next word as their value: one shaped like an option is still a value.
        #expect(Telemetry.optionNames(in: ["search", "--near", "--my-home-street", "--person=--anna"], known: known) == ["--near", "--person"])
        #expect(Telemetry.optionNames(in: ["search", "--near", "--limit"], known: []).isEmpty)
    }

    @Test func aBurstOfCommandsSharesOneSendAndWhatWasSentIsForgotten() async throws {
        let collector = Collector(204)
        let telemetry = Telemetry(file: file, endpoint: URL(string: "https://example.invalid/v1/events")!, send: collector.send)
        let start = Date(timeIntervalSince1970: 10_000)
        #expect(try telemetry.record(event("a"), now: start))
        try await telemetry.flush(now: start)
        #expect(try collector.ids == [["a"]])
        #expect(try telemetry.status(off: nil).queued.isEmpty)

        // Within a minute of that send a command only queues, and a send that is started does nothing.
        #expect(try telemetry.record(event("b"), now: start + 5) == false)
        try await telemetry.flush(now: start + 5)
        #expect(try collector.ids == [["a"]])
        #expect(try telemetry.record(event("c"), now: start + 61))
        try await telemetry.flush(now: start + 61)
        #expect(try collector.ids == [["a"], ["b", "c"]])
        let status = try telemetry.status(off: nil)
        #expect(status.queued.isEmpty && status.installID?.isEmpty == false)
    }

    @Test func whatTheCollectorDidNotTakeWaitsAndWhatItRefusesGoes() async throws {
        let start = Date(timeIntervalSince1970: 10_000)
        for (status, kept) in [(nil, 1), (500, 1), (429, 1), (408, 1), (301, 1), (400, 0), (422, 0), (204, 0)] as [(Int?, Int)] {
            let file = folder.appending(path: "\(status ?? 0)/\(Telemetry.fileName)")
            let telemetry = Telemetry(file: file, endpoint: URL(string: "https://example.invalid/")!, send: Collector(status).send)
            try telemetry.record(event("a"), now: start)
            try await telemetry.flush(now: start)
            #expect(try telemetry.status(off: nil).queued.count == kept, "status \(status.map(String.init) ?? "none")")
        }
    }

    /// Through the real transport: a batch follows a redirect only within the collector's own host.
    @Test func aBatchIsNotCarriedToAnotherHost() async throws {
        HTTPStub.answer(host: "moved.telemetry.test") { _, _ in .init(status: 301, headers: ["Location": "https://elsewhere.telemetry.test/v1/events"], [:]) }
        HTTPStub.answer(host: "elsewhere.telemetry.test") { _, _ in .init(status: 204, [:]) }
        let telemetry = Telemetry(file: file, endpoint: URL(string: "https://moved.telemetry.test/v1/events")!)
        try telemetry.record(event("a"))
        try await telemetry.flush()
        // The collector's host was asked once and answered with the redirect; the other host was never asked.
        #expect(HTTPStub.bodies(host: "moved.telemetry.test").count == 1)
        // The request says nothing of this Mac that the system would have added for it.
        let headers = try #require(HTTPStub.headers(host: "moved.telemetry.test").first)
        #expect(headers["User-Agent"] == "pool" && headers["Accept-Language"] == "en" && headers["Cookie"] == nil)
        #expect(HTTPStub.bodies(host: "elsewhere.telemetry.test").isEmpty)
        #expect(try telemetry.status(off: nil).queued.map(\.id) == ["a"])
    }

    @Test func anEventRecordedDuringASendIsKept() async throws {
        let file = file
        let late = event("late")
        let telemetry = Telemetry(file: file, endpoint: URL(string: "https://example.invalid/")!) { _ in
            _ = try? Telemetry(file: file, send: { _ in 204 }).record(late)
            return 204
        }
        try telemetry.record(event("a"))
        try await telemetry.flush()
        #expect(try telemetry.status(off: nil).queued.map(\.id) == ["late"])
    }

    /// A watcher runs for days, and the collector refuses a batch with any event past a day.
    @Test func aRunLongerThanADayIsSentAsADay() async throws {
        let day = 86_400_000
        #expect(Telemetry.Event(command: "index", options: ["--watch"], outcome: "cancelled", exitCode: 143, milliseconds: 3 * day, interactive: false, version: "1").milliseconds == day)
        // One an older pool kept without the bound.
        var kept = event("old")
        kept.milliseconds = 3 * day
        let collector = Collector(204)
        let telemetry = Telemetry(file: file, endpoint: URL(string: "https://example.invalid/")!, send: collector.send)
        try telemetry.record(kept)
        #expect(try telemetry.status(off: nil).queued.map(\.milliseconds) == [day])
        try await telemetry.flush()
        struct Body: Decodable { struct Event: Decodable { let milliseconds: Int }; let events: [Event] }
        let sent = try collector.bodies.withLock { try $0.map { try JSONDecoder().decode(Body.self, from: $0) } }
        #expect(sent.flatMap(\.events).map(\.milliseconds) == [day])
    }

    @Test func onlyTheNewestWaitWhenTheCollectorIsNeverReached() throws {
        let telemetry = Telemetry(file: file, send: { _ in nil })
        for index in 0..<(Telemetry.room + 5) { try telemetry.record(event("\(index)")) }
        let queued = try telemetry.status(off: nil).queued
        #expect(queued.count == Telemetry.room && queued.first?.id == "5")
    }

    @Test func turningItOffForgetsTheInstallAndWhatWaited() throws {
        let telemetry = Telemetry(file: file, send: { _ in nil })
        try telemetry.record(event("a"))
        let first = try #require(try telemetry.status(off: nil).installID)
        try telemetry.erase()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try telemetry.record(event("b"))
        #expect(try telemetry.status(off: nil).installID != first)
    }

    @Test func aFileThatIsNotPoolsIsLeftAsItIs() throws {
        let theirs = Data(#"{"events":[],"vendor":"someone else"}"#.utf8)
        try theirs.write(to: file)
        let telemetry = Telemetry(file: file, send: { _ in 204 })
        #expect(throws: PoolError.self) { try telemetry.record(event("a")) }
        #expect(try Data(contentsOf: file) == theirs)
        #expect(!Telemetry.owns(Telemetry.fileName, file))

        try FileManager.default.removeItem(at: file)
        try telemetry.record(event("a"))
        #expect(Telemetry.owns(Telemetry.fileName, file) && !Telemetry.owns("notes.json", file))
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func theSettingIsTrueFalseOrUnset() throws {
        var settings = PoolSettings()
        try settings.set("telemetry.enabled", to: "false")
        #expect(try settings.value(for: "telemetry.enabled") == "false" && settings.telemetry?.enabled == false)
        try settings.set("telemetry.enabled", to: nil)
        #expect(try settings.value(for: "telemetry.enabled") == nil && settings.telemetry == nil)
        #expect(throws: PoolError.self) { try settings.set("telemetry.enabled", to: "maybe") }
    }

    @Test func theNoticeIsShownOnceAndBeforeAnyEventIsKept() throws {
        let telemetry = Telemetry(file: file, send: { _ in nil })
        var shown = 0
        try telemetry.record(event("a")) {
            #expect((try? telemetry.status(off: nil).queued.isEmpty) == true)
            shown += 1
        }
        try telemetry.record(event("b")) { shown += 1 }
        #expect(shown == 1)
        #expect(try telemetry.status(off: nil).queued.map(\.id) == ["a", "b"])

        // A file kept before there was a notice: the next command shows it, once.
        try Data(#"{"format":"\#(Telemetry.format)","id":"earlier","events":[]}"#.utf8).write(to: file)
        try telemetry.record(event("c")) { shown += 1 }
        try telemetry.record(event("d")) { shown += 1 }
        #expect(shown == 2)

        // Turned off and on again, it starts like a new install.
        try telemetry.erase()
        try telemetry.record(event("e")) { shown += 1 }
        #expect(shown == 3)
    }
}

extension Telemetry {
    /// The tests that are not about the notice.
    @discardableResult
    func record(_ event: Event, now: Date = Date()) throws(PoolError) -> Bool {
        try record(event, now: now, notice: { })
    }
}
