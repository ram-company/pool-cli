import Foundation
@_spi(PoolCLI) @testable import PoolCLICore
import Testing

@Suite struct ChangeLogTests {
    let folder: URL
    var log: ChangeLog

    init() throws {
        folder = temporaryURL("change-log")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        log = ChangeLog(url: folder.appending(path: ChangeLog.fileName))
    }

    private func entry(_ id: String, _ state: ChangeLog.State = .applied, asked: Bool = true, source: String = "photos", undo: [String] = []) -> ChangeLog.Entry {
        .init(id: id, date: Date(timeIntervalSince1970: 1_000), source: source, change: "delete", state: state, asked: asked, photos: 1, changed: 1, album: nil, undo: undo, message: "", waiting: nil)
    }

    @Test func aLaterLineOfTheSameChangeReplacesTheFirstWhereItStood() throws {
        try log.append(entry("a", .unanswered))
        try log.append(entry("b"))
        try log.append(entry("a", .declined))
        #expect(try log.entries().map(\.id) == ["a", "b"])
        #expect(try log.entries().map(\.state) == [.declined, .applied])
    }

    @Test func theLogIsPoolsByItsFirstLineNotItsName() throws {
        let theirs = Data(#"{"version":"1.2.0"}\#n"#.utf8)
        try theirs.write(to: log.url)
        #expect(!ChangeLog.owns(ChangeLog.fileName, log.url))
        #expect(throws: PoolError.self) { try log.entries() }
        #expect(throws: PoolError.self) { try log.append(entry("a")) }
        #expect(try Data(contentsOf: log.url) == theirs)

        try FileManager.default.removeItem(at: log.url)
        try log.append(entry("a"))
        #expect(ChangeLog.owns(ChangeLog.fileName, log.url))
        #expect(!ChangeLog.owns("notes.jsonl", log.url))
        let unfinished = ChangeLog.fileName + ".\(UUID().uuidString).partial"
        try FileManager.default.copyItem(at: log.url, to: folder.appending(path: unfinished))
        #expect(ChangeLog.owns(unfinished, folder.appending(path: unfinished)))
    }

    @Test func aFullLogKeepsItsNewerHalfAndTheQuestionALaterCommandStillChecks() throws {
        var log = log
        log.room = 4_000
        // Two questions nobody answered: the first was overtaken by an answered one, the other is still the latest of its source.
        try log.append(entry("overtaken", .unanswered))
        try log.append(entry("answered"))
        try log.append(entry("open", .unanswered, source: "folder:/f", undo: ["pool albums create Trip 1 2"]))
        for index in 0..<80 { try log.append(entry("\(index)", asked: false)) }
        let entries = try log.entries()
        #expect(entries.count < 83 && entries.first?.id == "open" && entries.first?.undo == ["pool albums create Trip 1 2"])
        #expect(!entries.contains { $0.id == "overtaken" })
        #expect(try log.latestAsked(in: "photos")?.state != .unanswered)
        #expect(entries.last?.id == "79")
        #expect(try Data(contentsOf: log.url).count <= 4_000 + 400)
        #expect(ChangeLog.owns(ChangeLog.fileName, log.url))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [ChangeLog.fileName])
    }

    @Test func aLineLeftHalfWrittenDoesNotSwallowTheNext() throws {
        try log.append(entry("a"))
        let handle = try FileHandle(forWritingTo: log.url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(#"{"change":"favorite","date":"20"#.utf8))
        try handle.close()
        try log.append(entry("b", .unanswered))
        #expect(try log.entries().map(\.id) == ["a", "b"])
    }

    @Test func twoWritersLoseNoLineAcrossARewrite() async throws {
        var log = log
        log.room = 6_000
        let writer = log
        await withTaskGroup { group in
            for lane in 0..<4 {
                group.addTask { for index in 0..<50 { try? writer.append(entry("\(lane)-\(index)", .unanswered, source: "\(lane)-\(index)")) } }
            }
        }
        // Every line is the open question of a source of its own, which a rewrite keeps: none may be lost to a writer on the old file.
        #expect(try log.entries().count == 200)
    }
}
