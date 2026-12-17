import Foundation
public import PoolCLICore
@_spi(PoolCLI) import PoolPeople

/// The review of unnamed groups as a state machine: keys in, what to show out. It decides nothing
/// about people itself. Every answer is one `PeopleDesk` call and one save, so quitting at any point
/// loses nothing, and each is remembered as the commands that do the same.
public struct PeopleReview: Sendable {
    public typealias Face = (face: FaceRecord, row: PeopleDesk.SheetFace)

    /// One group asked about: "Who is this?".
    public struct Card: Sendable {
        public var group: PeopleDesk.GroupRow
        /// What the group was when it was read for this card: handed back with the answer.
        var seen: PeopleDesk.Seen
        /// The faces shown, best first; the last may be the group's odd one out.
        public var faces: [Face]
        /// Positions (from 0) of faces the person marked as someone else.
        public var removed = Set<Int>()
        /// The position a digit selected, waiting for `r`.
        public var selected: Int?
        public var name = LineEditor()
        public var typing = false
        /// The person an existing name was typed for, waiting for a second Enter: the same consent `--merge` is.
        var confirming: String?
    }

    /// One group that looks like someone with a name: "Same person?".
    public struct Pair: Sendable {
        public var group: PeopleDesk.GroupRow
        var seen: PeopleDesk.Seen
        public var likeness: People.Likeness
        public var groupFaces: [Face]
        public var personFaces: [Face]
    }

    public enum Screen: Sendable {
        case who(Card)
        case same(Pair)
        /// Nothing left to ask; an answer can still be taken back.
        case finished
    }

    public enum Effect: Sendable, Hashable {
        /// Only text changed.
        case redraw
        /// Other faces are on screen and must be loaded.
        case newFaces
        /// Write these targets' sheet and open it.
        case openSheet([String])
        case quit
    }

    public let desk: PeopleDesk
    public let minimumFaces: Int
    public private(set) var screen = Screen.finished
    /// What the last answer did, or why it was refused.
    public private(set) var message: String?
    public private(set) var position = 0
    public private(set) var total = 0
    private var people = [PeopleDesk.PersonRow]()
    /// This session's answers that still hold, each with the commands that repeat it and the decisions it wrote.
    private var answers = [(commands: [String], decisions: [Int])]()
    private var skipped = Set<String>()

    /// The commands that repeat this session's answers, in order, without the ones taken back.
    public var commands: [String] { answers.flatMap(\.commands) }

    /// Names for completion, safe to draw.
    public var names: [String] { people.map { Output.terminalSafe($0.name) } }

    /// Starts with the largest unnamed group, or with the "same person?" questions when `samePass`.
    public init(desk: PeopleDesk, minimumFaces: Int = 5, samePass: Bool = false) throws(PoolError) {
        self.desk = desk
        self.minimumFaces = minimumFaces
        if samePass { skipped = Set(try desk.groups(unnamed: true, minimumFaces: minimumFaces).map(\.id)) }
        try advance()
    }

    public static let shown = 6

    /// Puts the next thing to ask on screen: unnamed groups not yet skipped, then look-alikes of named people.
    private mutating func advance() throws(PoolError) {
        // The snapshot an answer carries is read before the faces the card shows: when anything moves
        // in between, the answer is refused, never taken for what is now there.
        let reading = try desk.read()
        let groups = try desk.reviewable(minimumFaces: minimumFaces, in: reading)
        people = try desk.list(includingHidden: true, in: reading)
        let open = groups.filter { !skipped.contains($0.group.id) }
        if let next = open.first {
            total = groups.count
            position = groups.count - open.count + 1
            screen = .who(Card(group: next.group, seen: next.seen, faces: try desk.sheetFaces(for: [next.group.id], count: Self.shown, in: reading)))
            return
        }
        let alike = groups.filter { $0.group.looksLike != nil }
        let asked = alike.filter { !skipped.contains("same " + $0.group.id) }
            .sorted { ($1.group.looksLike?.similarity ?? 0, $0.group.id) < ($0.group.looksLike?.similarity ?? 0, $1.group.id) }
        total = alike.count
        position = alike.count - asked.count + 1
        guard let next = asked.first, let likeness = next.group.looksLike else {
            screen = .finished
            return
        }
        screen = .same(Pair(
            group: next.group, seen: next.seen, likeness: likeness,
            groupFaces: try desk.sheetFaces(for: [next.group.id], count: Self.shown, in: reading),
            personFaces: try desk.sheetFaces(for: [likeness.person], count: Self.shown, in: reading)))
    }

    private enum Attempt {
        case done(PeopleDesk.Outcome)
        /// Refused as the plain command would be: a name that cannot be kept, say.
        case refused(String)
        /// What was on screen is no longer what is there; nothing was written.
        case stale
    }

    private func attempt(_ work: (PeopleDesk) throws(PoolError) -> PeopleDesk.Outcome) throws(PoolError) -> Attempt {
        do throws(PoolError) {
            return .done(try work(desk))
        } catch {
            if case .people(.changed) = error { return .stale }
            guard error.exitCode == 64 || error.code == "people.nothing_to_undo" else { throw error }
            return .refused(error.message + (error.hint.map { " " + $0 } ?? ""))
        }
    }

    /// One answer: one desk call, remembered with its commands when it was written. `commands` is
    /// given the outcome, since the id someone goes by is only settled by the save.
    private mutating func answer(
        _ commands: (PeopleDesk.Outcome) -> [String], _ work: (PeopleDesk) throws(PoolError) -> PeopleDesk.Outcome,
    ) throws(PoolError) -> Effect {
        switch try attempt(work) {
        case .done(let outcome):
            answers.append((commands(outcome), outcome.decisions))
            message = outcome.message
        case .refused(let why):
            message = why
            return .redraw
        case .stale:
            message = "This changed while it was on screen, so nothing was written. Here are the groups as they are now."
        }
        try advance()
        return .newFaces
    }

    /// Takes back this session's last answer, every decision of it and no other, in one save: each
    /// is named by its id, since another `pool` may have written the latest decision by now. Earlier
    /// sessions' answers are not this screen's to undo: `pool people undo` does that.
    private mutating func undo() throws(PoolError) -> Effect {
        guard let last = answers.last else {
            message = "Nothing to take back in this session."
            return .redraw
        }
        // Refused means none of it holds any more: someone took it back already.
        _ = try attempt { desk throws(PoolError) in try desk.undo(decisions: last.decisions) }
        answers.removeLast()
        message = "Took back: " + last.commands.joined(separator: "; ")
        try advance()
        return .newFaces
    }

    public mutating func handle(_ key: TerminalKey) throws(PoolError) -> Effect {
        if key == .control("c") || key == .control("d") { return .quit }
        switch screen {
        case .finished:
            switch key {
            case .character("u"): return try undo()
            case .character("q"), .escape, .enter: return .quit
            default: return .redraw
            }
        case .same(let pair): return try handle(key, pair: pair)
        case .who(var card):
            let effect = card.typing ? try type(key, card: &card) : try command(key, card: &card)
            // Another card is on screen after `newFaces`; otherwise this one keeps what the key changed.
            if effect != .newFaces, effect != .quit { screen = .who(card) }
            return effect
        }
    }

    private mutating func command(_ key: TerminalKey, card: inout Card) throws(PoolError) -> Effect {
        let group = card.group.id, seen = card.seen
        switch key {
        case .character("q"), .escape: return .quit
        case .character("s"), .right:
            skipped.insert(group)
            message = nil
            try advance()
            return .newFaces
        case .character("x"):
            return try answer({ _ in ["pool people ignore \(group)"] }) { desk throws(PoolError) in try desk.ignore(group, seen: seen) }
        case .character("m"):
            guard let likeness = card.group.looksLike else {
                message = "This group does not look like anyone with a name yet."
                return .redraw
            }
            return try save(card: card, as: likeness.name, into: likeness.person)
        case .character("u"): return try undo()
        case .character("o"): return .openSheet([group])
        case .character("r"):
            guard let selected = card.selected else {
                message = "Press a face's number first, then r."
                return .redraw
            }
            card.removed.formSymmetricDifference([selected])
            card.selected = nil
            message = card.removed.isEmpty ? nil : "Marked faces are left out when you save a name."
        case .character(let digit) where digit.wholeNumberValue.map { (1...card.faces.count).contains($0) } == true:
            card.selected = (digit.wholeNumberValue ?? 1) - 1
        case .character("n"):
            card.typing = true
            card.selected = nil
        case .tab:
            // The field shows who the group looks like as a suggestion: Tab takes it, as it takes any suggestion.
            guard let likeness = card.group.looksLike else { break }
            card.typing = true
            card.selected = nil
            card.name = LineEditor(Output.terminalSafe(likeness.name))
        case .character(let character) where character.isUppercase || !character.isASCII:
            card.typing = true
            card.selected = nil
            card.name.handle(key)
        case .paste:
            card.typing = true
            card.name.handle(key)
        default: break
        }
        return .redraw
    }

    private mutating func type(_ key: TerminalKey, card: inout Card) throws(PoolError) -> Effect {
        switch key {
        case .escape:
            card.typing = false
            card.confirming = nil
            card.name.clear()
            message = nil
        case .tab:
            card.confirming = nil
            card.name.complete(from: names)
        case .right where card.name.cursor == card.name.characters.count:
            // At the end of the text there is nowhere to move: Right takes the suggestion, as Tab does.
            card.confirming = nil
            card.name.complete(from: names)
        case .enter:
            // The form a name is kept in is the form it is looked up and shown in.
            let name = Output.terminalSafe(card.name.text).trimmingCharacters(in: .whitespaces)
            // An empty name stays a name being typed: leaving here would turn the next letters into commands.
            guard !name.isEmpty else { return .redraw }
            let key = PeopleRecord.key(name)
            let known = people.filter { PeopleRecord.key($0.name) == key || (key == "me" && $0.kind == "me") }
            guard let match = known.first else { return try save(card: card, as: name, into: nil) }
            guard known.count == 1 else {
                message = "\(known.count) people are called \(Output.terminalSafe(match.name)). Say which with the plain command: pool people merge \(card.group.id) --into ID (ids: \(known.map(\.id).joined(separator: ", ")))."
                return .redraw
            }
            // The plain command refuses a name someone has unless `--merge` says so; here a second Enter says so.
            guard card.confirming == match.id else {
                card.confirming = match.id
                message = "Someone is already called \(Output.terminalSafe(match.name)). Enter again if this group is that person too, or change the name."
                return .redraw
            }
            return try save(card: card, as: match.name, into: match.id)
        default:
            card.confirming = nil
            card.name.handle(key)
        }
        return .redraw
    }

    /// Names the group, or merges it into `person` when the name is someone's already, without the
    /// faces marked as someone else: one save, and one answer for undo.
    private mutating func save(card: Card, as name: String, into person: String?) throws(PoolError) -> Effect {
        let group = card.group.id, seen = card.seen
        let removed = card.removed.sorted().map { card.faces[$0].row.face }
        return try answer({ outcome in
            // The id someone only Photos named goes by is the record's own after the save.
            let who = person.map { _ in outcome.person ?? name } ?? name
            let first = person == nil ? "pool people name \(group) \(Argv.quoted(name))" : "pool people merge \(group) --into \(Argv.quoted(who))"
            return [first] + removed.map { "pool people remove-face \($0) --person \(Argv.quoted(who))" }
        }) { desk throws(PoolError) in
            if let person { return try desk.merge([group], into: person, without: removed, seen: seen) }
            return try desk.name(group, as: name, without: removed, seen: seen)
        }
    }

    private mutating func handle(_ key: TerminalKey, pair: Pair) throws(PoolError) -> Effect {
        // By id: two people may share a name, and the faces shown are this person's.
        let group = pair.group.id, person = pair.likeness.person, seen = pair.seen
        switch key {
        case .character("q"), .escape: return .quit
        case .character("y"):
            return try answer({ outcome in ["pool people merge \(group) --into \(Argv.quoted(outcome.person ?? person))"] }) { desk throws(PoolError) in
                try desk.merge([group], into: person, seen: seen)
            }
        case .character("n"):
            return try answer({ _ in ["pool people different \(group) \(Argv.quoted(person))"] }) { desk throws(PoolError) in
                try desk.different(group, person, seen: seen)
            }
        case .character("?"), .character("s"), .right:
            skipped.insert("same " + group)
            message = nil
            try advance()
            return .newFaces
        case .character("u"): return try undo()
        case .character("o"): return .openSheet([group, person])
        default: return .redraw
        }
    }

    /// Something the screen itself has to tell: a sheet that could not be opened, say.
    public mutating func say(_ text: String) { message = text }

    /// The smallest window the questions and their keys can be read in.
    public static let minimumSize = (columns: 40, rows: 12)

    /// How many terminal cells a character takes: two for East Asian wide characters and emoji,
    /// none for a mark that sits on the character before it. Close enough to keep a line in its row.
    static func cells(_ character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 0 }
        if scalar.properties.isEmojiPresentation || character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) { return 2 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD: return 2
        default: return scalar.properties.generalCategory == .nonspacingMark || scalar.properties.generalCategory == .format ? 0 : 1
        }
    }

    static func cells(_ text: String) -> Int { text.reduce(0) { $0 + cells($1) } }

    /// The start of `text` that fits `width` cells.
    static func clipped(_ text: String, to width: Int) -> String {
        var used = 0
        return String(text.prefix { character in
            used += cells(character)
            return used <= width
        })
    }

    /// `text` broken at spaces into lines of at most `width` cells.
    static func wrapped(_ text: String, to width: Int) -> [String] {
        var lines = [String](), line = ""
        for word in text.split(separator: " ") {
            if !line.isEmpty, cells(line) + 1 + cells(String(word)) > width {
                lines.append(line)
                line = ""
            }
            line += (line.isEmpty ? "" : " ") + word
        }
        return line.isEmpty ? lines : lines + [line]
    }
}
