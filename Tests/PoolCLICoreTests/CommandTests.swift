import ArgumentParser
import Darwin
import Foundation
@_spi(PoolCLI) @testable import pool
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite(.hermetic) struct LabelCommandTests {
    @Test func labelTakesTheFiltersButNoSearchOption() throws {
        let help = LabelCommand.helpMessage(includeHidden: true, columns: 10_000)
        for search in ["--min-score", "--not", "--hybrid", "--partial"] { #expect(!help.contains(search), "\(search)") }
        for kept in ["--screenshot", "--near", "--limit", "--sort", "--distinct"] { #expect(help.contains(kept), "\(kept)") }
        #expect(throws: (any Error).self) { try LabelCommand.parse(["--labels", "l.json", "--min-score", "0.1"]) }
    }

    /// A photo that could not be loaded was never asked, so it says nothing about the decider.
    @Test func aDeciderThatFailedEveryPhotoItWasAskedAboutStopsTheRun() {
        let down = PoolError.verifier("Ollama is not running")
        #expect(LabelCommand.sharedFailure([.failed(down), .notLoaded, .failed(down)]) == down)
        #expect(LabelCommand.sharedFailure([.failed(down), .answered]) == nil)
        #expect(LabelCommand.sharedFailure([.failed(down), .failed(.verifier("another"))]) == nil)
        #expect(LabelCommand.sharedFailure([.notLoaded, .notLoaded]) == nil)
    }
}

@Suite(.hermetic) struct AreasCommandTests {
    @Test func verifyingLooksAtThreeTimesThePicksUpToTheLargestNumber() {
        #expect(AreasCommand.candidates(4, verify: true) == 12)
        #expect(AreasCommand.candidates(4, verify: false) == 4)
        #expect(AreasCommand.candidates(.max, verify: true) > .max / 2)
    }
}

@Suite(.hermetic) struct ServiceCommandTests {
    @Test func aServiceThatCouldNotBeStoppedOrRemovedIsAFailure() throws {
        let folder = temporaryURL("service")
        let plist = folder.appending(path: "day.pool.index.plist")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: plist)

        let refused = #expect(throws: PoolError.self) {
            try ServiceCommand.Uninstall.remove(loaded: true, stop: { () throws(PoolError) in throw .io("launchctl could not stop day.pool.index") }, plist: plist)
        }
        #expect(refused?.code == "io" && FileManager.default.fileExists(atPath: plist.path))

        // A folder this user may not write keeps the file; root may write anywhere.
        if geteuid() != 0 {
            chmod(folder.path, 0o500)
            defer { chmod(folder.path, 0o700) }
            #expect(throws: PoolError.self) { try ServiceCommand.Uninstall.remove(loaded: false, stop: { }, plist: plist) }
        }

        try ServiceCommand.Uninstall.remove(loaded: false, stop: { }, plist: plist)
        #expect(!FileManager.default.fileExists(atPath: plist.path))
        // Nothing installed is nothing to remove.
        try ServiceCommand.Uninstall.remove(loaded: false, stop: { }, plist: plist)
    }
}

@Suite(.hermetic) struct DecidersCommandTests {
    @Test func aDeciderWhoseProviderIsUnknownLeavesTheRestListed() throws {
        var config = PoolSettings()
        config.deciders = [Decider(id: "lost", provider: "nowhere", model: "m")]
        let (rows, broken) = try DecidersCommand.rows(config: config)
        #expect(rows.map(\.id) == Deciders.builtIn.map(\.id))
        #expect(broken.map(\.id) == ["lost"] && broken.first?.error.message.contains("nowhere") == true)
    }
}

@Suite(.hermetic) struct LogFileTests {
    @Test func aLogPastItsLimitStartsAgainAndKeepsTheOneBefore() throws {
        let folder = temporaryURL("log")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = folder.appending(path: "index.log"), other = folder.appending(path: "mine.json")
        // launchd's two descriptors, one appending and one not, and one the person redirected elsewhere.
        let appending = open(log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644), plain = open(log.path, O_WRONLY), theirs = open(other.path, O_WRONLY | O_CREAT, 0o644)
        defer { [appending, plain, theirs].forEach { close($0) } }
        let pass = [UInt8](repeating: 0x61, count: 600)
        func write(_ descriptor: Int32, _ bytes: [UInt8]) { _ = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) } }
        write(appending, pass)
        lseek(plain, 0, SEEK_END)
        write(plain, pass)
        write(theirs, pass + pass)

        LogFile.rotate(log, writtenBy: [appending, plain, theirs], limit: 1000)
        #expect(try Data(contentsOf: LogFile.previous(log)).count == 1200)
        write(plain, [0x62])
        write(appending, [0x63])
        #expect(try Data(contentsOf: log) == Data("bc".utf8))
        #expect(try Data(contentsOf: other).count == 1200)

        // Under the limit, or written by nobody here, it stays as it is.
        LogFile.rotate(other, writtenBy: [appending, plain], limit: 1000)
        LogFile.rotate(log, writtenBy: [appending, plain], limit: 1000)
        #expect(try Data(contentsOf: other).count == 1200 && !FileManager.default.fileExists(atPath: LogFile.previous(other).path))
        #expect(try Data(contentsOf: log) == Data("bc".utf8) && Data(contentsOf: LogFile.previous(log)).count == 1200)
    }
}
