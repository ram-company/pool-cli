import Foundation
import PoolCLICore

/// One thing the person did at the keyboard, read from the bytes a terminal in raw mode sends.
public enum TerminalKey: Sendable, Hashable {
    case character(Character)
    case enter, tab, escape, backspace, delete
    case left, right, up, down, home, end
    /// Ctrl and a letter, as the lowercase letter: Ctrl-C is `control("c")`.
    case control(Character)
    /// Text pasted in one go: never read as commands, whatever it holds.
    case paste(String)
}

/// Turns raw bytes into keys. Bytes arrive in any split a read happens to make, so it keeps what is
/// still incomplete (half a UTF-8 character, half an escape sequence, a paste or a terminal's reply
/// not yet closed) for as long as it takes: only a bare Escape is settled by time. Whatever is not
/// a key the review knows (a reply, Alt with a letter, bytes that are not UTF-8) is taken as no key,
/// never as the keys its bytes would spell.
public struct TerminalKeyParser: Sendable {
    private enum State: Sendable {
        case keys
        /// Between the marks of a bracketed paste: everything is text.
        case paste([UInt8])
        /// Inside a string the terminal sends on its own, until its end mark. Nothing of it is kept.
        case reply(endsWithBell: Bool, escaped: Bool)
    }

    private var pending = [UInt8]()
    private var state = State.keys

    public init() { }

    private static let pasteEnd = Array("\u{1B}[201~".utf8)
    /// A paste longer than a name could ever be keeps its first bytes only; the rest is dropped up to its end mark.
    static let pasteLimit = 4096

    /// What the front of `pending` is.
    private enum Token {
        case key(TerminalKey?)
        case pasteStart
        case replyStart(endsWithBell: Bool)
    }

    /// Feeds bytes in and gives back every key they complete.
    public mutating func feed(_ bytes: some Sequence<UInt8>) -> [TerminalKey] {
        pending += bytes
        var keys = [TerminalKey]()
        while !pending.isEmpty {
            switch state {
            case .paste(var pasted):
                let end = Self.range(of: Self.pasteEnd, in: pending)
                // Without the closing mark yet, keep a tail that may be its start.
                let taken = end?.lowerBound ?? pending.count - Self.markPrefix(at: pending)
                pasted += pending[..<taken].prefix(max(0, Self.pasteLimit - pasted.count))
                pending.removeSubrange(..<(end?.upperBound ?? taken))
                guard end != nil else {
                    state = .paste(pasted)
                    return keys
                }
                state = .keys
                keys.append(.paste(String(decoding: pasted, as: UTF8.self)))
            case .reply(let endsWithBell, var escaped):
                var used = 0, ended = false
                for byte in pending {
                    // Ctrl-C is never part of a reply: it ends one left open, and is the next key.
                    if byte == 0x03 { ended = true; break }
                    used += 1
                    if (byte == 0x5C && escaped) || (byte == 0x07 && endsWithBell) { ended = true; break }
                    escaped = byte == 0x1B
                }
                pending.removeFirst(used)
                state = ended ? .keys : .reply(endsWithBell: endsWithBell, escaped: escaped)
            case .keys:
                guard let (token, length) = next() else { return keys }
                pending.removeFirst(length)
                switch token {
                case .key(let key): if let key { keys.append(key) }
                case .pasteStart: state = .paste([])
                case .replyStart(let endsWithBell): state = .reply(endsWithBell: endsWithBell, escaped: false)
                }
            }
        }
        return keys
    }

    /// The reader calls this when a read came back empty. An Escape on its own looks like the start
    /// of a sequence, so it is a key only now. Anything else half-read stays half-read: its end may
    /// arrive after any pause, and must not be read as keys then.
    public mutating func flush() -> [TerminalKey] {
        guard case .keys = state, pending == [0x1B] else { return [] }
        pending.removeAll()
        return [.escape]
    }

    /// How many bytes at the end of `bytes` could be the start of the paste's closing mark.
    private static func markPrefix(at bytes: [UInt8]) -> Int {
        for length in stride(from: min(bytes.count, pasteEnd.count - 1), to: 0, by: -1) where bytes.suffix(length).elementsEqual(pasteEnd.prefix(length)) {
            return length
        }
        return 0
    }

    /// The token at the front of `pending` and how many bytes it took; nil while it is incomplete.
    /// A sequence that means nothing here is consumed as no key.
    private func next() -> (token: Token, length: Int)? {
        let first = pending[0]
        switch first {
        case 0x1B:
            guard pending.count > 1 else { return nil }
            switch pending[1] {
            case 0x5B, 0x4F: return sequence()
            // A string the terminal sends on its own (a reply to a query): up to its end mark.
            case 0x50, 0x58, 0x5E, 0x5F: return (.replyStart(endsWithBell: false), 2)
            case 0x5D: return (.replyStart(endsWithBell: true), 2)
            // Alt with a key: not Escape followed by that key, which would act as a command.
            case 0x20...: return (.key(nil), 2)
            // Escape and then Escape, Ctrl-C or Enter are two keys.
            default: return (.key(.escape), 1)
            }
        case 0x0D, 0x0A: return (.key(.enter), 1)
        case 0x09: return (.key(.tab), 1)
        case 0x7F, 0x08: return (.key(.backspace), 1)
        case 0x01...0x1A: return (.key(.control(Character(UnicodeScalar(first + 0x60)))), 1)
        case 0x00, 0x1C...0x1F: return (.key(nil), 1)
        case 0x20...0x7E: return (.key(.character(Character(UnicodeScalar(first)))), 1)
        default: return character()
        }
    }

    /// CSI and SS3: parameters, then one final byte from @ to ~.
    private func sequence() -> (token: Token, length: Int)? {
        // Ctrl-C is never part of a sequence: it ends one left open, and is the next key.
        guard let final = pending.dropFirst(2).firstIndex(where: { (0x40...0x7E).contains($0) || $0 == 0x03 }) else {
            return pending.count > 32 ? (.key(nil), pending.count) : nil
        }
        guard pending[final] != 0x03 else { return (.key(nil), final) }
        switch String(decoding: pending[2...final], as: UTF8.self) {
        case "A": return (.key(.up), final + 1)
        case "B": return (.key(.down), final + 1)
        case "C": return (.key(.right), final + 1)
        case "D": return (.key(.left), final + 1)
        case "H", "1~", "7~": return (.key(.home), final + 1)
        case "F", "4~", "8~": return (.key(.end), final + 1)
        case "3~": return (.key(.delete), final + 1)
        case "200~": return (.pasteStart, final + 1)
        default: return (.key(nil), final + 1)
        }
    }

    /// One character of two to four UTF-8 bytes. A byte that cannot start one, or a character cut
    /// short by a byte that does not continue it, is dropped without taking the byte after it.
    private func character() -> (token: Token, length: Int)? {
        let length: Int
        switch pending[0] {
        case 0xC2...0xDF: length = 2
        case 0xE0...0xEF: length = 3
        case 0xF0...0xF4: length = 4
        default: return (.key(nil), 1)
        }
        for index in 1..<length {
            guard index < pending.count else { return nil }
            guard pending[index] & 0xC0 == 0x80 else { return (.key(nil), index) }
        }
        let text = String(bytes: pending[..<length], encoding: .utf8)
        return (.key(text?.first.flatMap { $0 == "\u{FFFD}" ? nil : .character($0) }), length)
    }

    private static func range(of needle: [UInt8], in bytes: [UInt8]) -> Range<Int>? {
        guard bytes.count >= needle.count else { return nil }
        for start in 0...(bytes.count - needle.count) where bytes[start..<start + needle.count].elementsEqual(needle) {
            return start..<start + needle.count
        }
        return nil
    }
}

/// One line of text being typed, edited by whole characters (an emoji or an accented letter is one
/// step), with completion from a list of known values.
public struct LineEditor: Sendable, Hashable {
    public private(set) var characters = [Character]()
    public private(set) var cursor = 0

    public init(_ text: String = "") {
        characters = Array(text)
        cursor = characters.count
    }

    public var text: String { String(characters) }

    /// Applies a key; one the line has no use for changes nothing.
    public mutating func handle(_ key: TerminalKey) {
        switch key {
        // The line only ever holds what is kept: one line, and nothing a terminal would act on.
        case .character(let character):
            insert(Output.terminalSafe(String(character)))
        case .paste(let text):
            insert(Output.terminalSafe(text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""))
        case .backspace:
            guard cursor > 0 else { return }
            characters.remove(at: cursor - 1)
            cursor -= 1
        case .delete:
            guard cursor < characters.count else { return }
            characters.remove(at: cursor)
        case .left: cursor = max(0, cursor - 1)
        case .right: cursor = min(characters.count, cursor + 1)
        case .home, .control("a"): cursor = 0
        case .end, .control("e"): cursor = characters.count
        case .control("u"):
            characters.removeFirst(cursor)
            cursor = 0
        case .control("k"): characters.removeLast(characters.count - cursor)
        default: break
        }
    }

    /// Text that joins what is before it (an accent after its letter, the parts of an emoji typed one
    /// by one) becomes one character with it, so the line is divided again after every insert.
    private mutating func insert(_ text: String) {
        let before = String(characters[..<cursor]) + text, after = String(characters[cursor...])
        characters = Array(before + after)
        cursor = min(before.count, characters.count)
    }

    /// Fills in the rest of the one value that starts with what is typed, any case; with several,
    /// as far as they agree. Returns the values that still match.
    @discardableResult
    public mutating func complete(from values: [String]) -> [String] {
        let typed = text.lowercased()
        guard !typed.isEmpty else { return [] }
        let matches = values.filter { $0.lowercased().hasPrefix(typed) }.sorted()
        guard var common = matches.first else { return [] }
        for match in matches.dropFirst() { common = String(zip(common, match).prefix { $0.lowercased() == $1.lowercased() }.map(\.0)) }
        if common.count >= characters.count {
            characters = Array(common)
            cursor = characters.count
        }
        return matches
    }

    public mutating func clear() {
        characters = []
        cursor = 0
    }
}
